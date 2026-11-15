import { subjectSegmentation } from '@kit.CoreVisionKit';
import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 分割结果。
 * code: 0 成功；1 服务初始化失败；2 未返回可用结果；3 结果全透明；4 调用异常；
 *       5 分割未识别出可分离主体（已降级为全不透明，调用方应提示转手动抠图）
 * fg: 画布底图（通常为带 AI 透明通道的前景图；降级时即为原图）
 */
export interface SegOutcome {
  ok: boolean;
  code: number;
  fg?: image.PixelMap;
  alpha?: Uint8Array;
  width: number;
  height: number;
}

/**
 * 图片解码 + Core Vision Kit 主体分割。
 * 注意：主体分割依赖设备端侧 NPU，仅支持真机，不支持模拟器。
 */
export class SegUtil {
  /** 处理用最长边（分割属于计算密集型，限制尺寸兼顾速度与内存） */
  static readonly MAX_EDGE: number = 1440;

  /** 设备是否具备端侧主体分割能力 */
  static supported(): boolean {
    return canIUse('SystemCapability.AI.Vision.SubjectSegmentation');
  }

  /**
   * 从相册 uri 解码 PixelMap，最长边压缩到 MAX_EDGE。
   */
  static async decodeFromUri(uri: string): Promise<image.PixelMap | undefined> {
    let file: fileIo.File | undefined = undefined;
    let source: image.ImageSource | undefined = undefined;
    try {
      file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      source = image.createImageSource(file.fd);
      // 注意用 Sync 版本：getImageInfo() 返回 Promise<ImageInfo>，不能直接取 .size
      const info = source.getImageInfoSync();
      const sw = info.size.width;
      const sh = info.size.height;
      if (sw <= 0 || sh <= 0) {
        return undefined;
      }
      const k = Math.min(1, SegUtil.MAX_EDGE / Math.max(sw, sh));
      const pm = await source.createPixelMap({
        desiredSize: {
          width: Math.max(1, Math.round(sw * k)),
          height: Math.max(1, Math.round(sh * k))
        },
        // 显式指定 RGBA_8888：后续要读 alpha 通道并做像素级合成，
        // 依赖默认格式在不同机型上可能拿到 RGB_565 等无 alpha 的排布
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: true
      });
      return pm;
    } catch (err) {
      console.error('[SegUtil] decodeFromUri failed: ' + JSON.stringify(err));
      return undefined;
    } finally {
      if (source) {
        source.release();
      }
      if (file) {
        try {
          fileIo.closeSync(file);
        } catch (err) {
          console.warn('[SegUtil] close file failed: ' + JSON.stringify(err));
        }
      }
    }
  }

  /**
   * 执行端侧主体分割，返回底图（带 AI 透明通道）与基础 alpha 掩码。
   *
   * 关于底图的三级降级（保证任何机型上都至少有「手动抠图」可用）：
   *   1. foregroundImage 与原图同尺寸 → 它自带 alpha，直接作底图，alpha 取其 alpha 通道
   *   2. 尺寸不一致（某些实现会按主体外接框裁剪前景图）→ 退回用原图作底图，
   *      alpha 取自 mattingList（官方掩码数组，0-255）
   *   3. 两者都不可用 → 原图作底图 + 全不透明 alpha，即「纯手动模式」
   */
  static async runSegmentation(src: image.PixelMap): Promise<SegOutcome> {
    const fail = (code: number): SegOutcome => ({ ok: false, code: code, width: 0, height: 0 });
    const initOk = await subjectSegmentation.init();
    if (!initOk) {
      return fail(1);
    }
    let generated: image.PixelMap | undefined = undefined;
    let keepGenerated: boolean = false;
    try {
      const config: subjectSegmentation.SegmentationConfig = {
        maxCount: 8,
        enableSubjectDetails: false,
        enableSubjectForegroundImage: true
      };
      const visionInfo: subjectSegmentation.VisionInfo = { pixelMap: src };
      const res: subjectSegmentation.SegmentationResult = await subjectSegmentation.doSegmentation(visionInfo, config);
      const full: subjectSegmentation.SubjectResult | undefined = res.fullSubject;
      if (!full) {
        return fail(2);
      }
      const origSize = src.getImageInfoSync().size;
      const ow = origSize.width;
      const oh = origSize.height;
      if (ow <= 0 || oh <= 0) {
        return fail(2);
      }
      let base: image.PixelMap = src;
      let alpha: Uint8Array = new Uint8Array(ow * oh).fill(255);
      const fg = full.foregroundImage;
      generated = fg;
      if (fg) {
        const fs = fg.getImageInfoSync().size;
        if (fs.width === ow && fs.height === oh) {
          // 主路径：前景图与原图同尺寸，自带 alpha 通道
          base = fg;
          alpha = SegUtil.extractAlpha(SegUtil.readRGBA(fg), ow, oh);
        }
      }
      if (base === src) {
        // 降级路径：尝试用官方 mattingList 作 alpha
        const matte = full.mattingList;
        if (matte && matte.length === ow * oh) {
          const a = new Uint8Array(ow * oh);
          for (let i = 0; i < a.length; i++) {
            const v = matte[i];
            a[i] = v < 0 ? 0 : (v > 255 ? 255 : v);
          }
          alpha = a;
        }
      }
      // 有效性校验：无人像/纯风景等场景可能返回全透明或全不透明。
      // 全不透明视为「分割未生效」，交由调用方降级为手动模式，不作为错误。
      let opaque = 0;
      let clear = 0;
      const total = ow * oh;
      for (let i = 0; i < alpha.length; i++) {
        if (alpha[i] > 245) {
          opaque++;
        } else if (alpha[i] < 10) {
          clear++;
        }
      }
      if (opaque >= total * 0.995) {
        // 掩码几乎全不透明：AI 没识别出可分离的主体，退化为手动模式
        keepGenerated = base === generated;
        return { ok: true, code: 5, fg: base, alpha: new Uint8Array(ow * oh).fill(255), width: ow, height: oh };
      }
      if (clear >= total * 0.995) {
        return fail(3);
      }
      keepGenerated = base === generated;
      return { ok: true, code: 0, fg: base, alpha: alpha, width: ow, height: oh };
    } catch (err) {
      const e = err as BusinessError;
      console.error('[SegUtil] runSegmentation error, code=' + e.code + ' msg=' + e.message);
      return fail(4);
    } finally {
      if (generated && generated !== src && !keepGenerated) {
        generated.release();
      }
      try {
        await subjectSegmentation.release();
      } catch (err) {
        console.warn('[SegUtil] segmentation service release failed');
      }
    }
  }

  /** 读取 PixelMap 的 RGBA 字节（w*h*4） */
  static readRGBA(pm: image.PixelMap): Uint8Array {
    const size = pm.getImageInfoSync().size;
    const buf = new ArrayBuffer(size.width * size.height * 4);
    pm.readPixelsToBufferSync(buf);
    return new Uint8Array(buf);
  }

  /** 从 RGBA 字节提取 alpha 通道（w*h） */
  static extractAlpha(rgba: Uint8Array, w: number, h: number): Uint8Array {
    const alpha = new Uint8Array(w * h);
    for (let i = 0, j = 3; i < alpha.length; i++, j += 4) {
      alpha[i] = rgba[j];
    }
    return alpha;
  }

  /** 用 RGBA 字节创建 PixelMap（导出用） */
  static async pixelMapFromRGBA(rgba: Uint8Array, w: number, h: number): Promise<image.PixelMap> {
    return Promise.resolve(image.createPixelMapSync(rgba.buffer, {
      size: { width: w, height: h },
      srcPixelFormat: image.PixelMapFormat.RGBA_8888,
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.UNPREMUL,
      editable: true
    }));
  }

  /** 打包为 PNG 字节 */
  static async packPng(pm: image.PixelMap): Promise<ArrayBuffer> {
    const packer: image.ImagePacker = await image.createImagePacker();
    try {
      const opt: image.PackingOption = { format: 'image/png', quality: 100 };
      return await packer.packing(pm, opt);
    } finally {
      await packer.release();
    }
  }
}
