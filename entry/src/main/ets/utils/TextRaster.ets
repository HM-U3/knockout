/**
 * 把离屏画布取回的像素对齐成「声明尺寸」，供导出时叠加文字使用。
 *
 * 背景（真机实测，2026-11-28）：300×100 的 PX 离屏画布上
 * `getImageData(0, 0, 300, 100)` 返回的就是 300×100（内容 1:1），
 * 但这段 API 的单位语义在不同设备/版本上会出现「按 vp 解释」或「按密度放大」的返回。
 * 一旦**实际行宽 ≠ 声明宽度**，按声明宽度去读像素就会把文字纵向压扁成一片横条纹。
 *
 * 历史实现靠「用字节数反推宽高」，会推出 w×dens² 这种自洽但完全错误的解 —— 条纹正是这么来的。
 * 这里改成确定的优先级，绝不反推：
 *   1) 宽高与字节数一致 → 相同就原样返回，更大就裁左上角，更小才最近邻放大
 *   2) 宽高信息不可信但字节数正好等于声明尺寸 → 视为已对齐
 *   3) 其余情况一律判为不可用（宁可丢这段文字，也不要在导出图上画出一片条纹）
 */
export class TextRaster {
  /**
   * @param src 画布取回的原始像素（RGBA，逐行紧密排列）
   * @param srcW 取回数据的真实宽度；不可信时传 0
   * @param srcH 取回数据的真实高度；不可信时传 0
   * @param wantW 期望宽度（图像像素）
   * @param wantH 期望高度（图像像素）
   * @returns 长度严格等于 wantW*wantH*4 的像素块；无法对齐时返回 undefined
   */
  static align(src: Uint8Array | Uint8ClampedArray, srcW: number, srcH: number,
    wantW: number, wantH: number): Uint8Array | undefined {
    // 期望尺寸一律先取整：像素块的长度必须是整数，否则调用方 patch.w*patch.h*4 会对不上
    const wW = Math.round(wantW);
    const wH = Math.round(wantH);
    if (!(wW > 0 && wH > 0) || src.length <= 0) {
      return undefined;
    }
    const want = wW * wH * 4;
    const sw = Math.round(srcW);
    const sh = Math.round(srcH);
    const dimsTrusted = sw > 0 && sh > 0 && sw * sh * 4 === src.length;
    if (!dimsTrusted) {
      // 宽高不可信：只有字节数正好对上声明尺寸时才敢直接用
      if (src.length === want) {
        const out = new Uint8Array(want);
        out.set(src);
        return out;
      }
      return undefined;
    }
    if (sw === wW && sh === wH) {
      const out = new Uint8Array(want);
      out.set(src);
      return out;
    }
    if (sw >= wW && sh >= wH) {
      // 多读到的部分只会在右侧/下方（读取起点固定在左上角），内容 1:1 落在左上角，裁掉多余的
      const out = new Uint8Array(want);
      for (let y = 0; y < wH; y++) {
        const from = y * sw * 4;
        out.set(src.subarray(from, from + wW * 4), y * wW * 4);
      }
      return out;
    }
    // 读到的区域比声明的还小：只能最近邻放大
    const out = new Uint8Array(want);
    for (let y = 0; y < wH; y++) {
      const sy = Math.min(sh - 1, Math.floor(y * sh / wH));
      for (let x = 0; x < wW; x++) {
        const sx = Math.min(sw - 1, Math.floor(x * sw / wW));
        const si = (sy * sw + sx) * 4;
        const di = (y * wW + x) * 4;
        out[di] = src[si];
        out[di + 1] = src[si + 1];
        out[di + 2] = src[si + 2];
        out[di + 3] = src[si + 3];
      }
    }
    return out;
  }

  /**
   * 扫描 alpha 通道，返回真正有内容的外接框 [x0, y0, x1, y1]（闭区间，画布像素）；全透明返回 undefined。
   *
   * 导出文字时用它来裁 patch：`measureText` 给的是**前进宽度**，既不含字形外延也不含
   * 字体回退后的实际墨迹，按它裁会把字形切掉一截（症状就是「字显示不全」）。
   * 改成「画布给足、画完按墨迹裁」，位置和尺寸都以真实像素为准。
   */
  static contentBox(src: Uint8Array | Uint8ClampedArray, w: number, h: number,
    alphaThreshold: number): number[] | undefined {
    const W = Math.round(w);
    const H = Math.round(h);
    if (!(W > 0 && H > 0) || src.length !== W * H * 4) {
      return undefined;
    }
    const th = Math.max(0, Math.round(alphaThreshold));
    let x0 = W;
    let y0 = H;
    let x1 = -1;
    let y1 = -1;
    for (let y = 0; y < H; y++) {
      const rowBase = y * W * 4;
      for (let x = 0; x < W; x++) {
        if (src[rowBase + x * 4 + 3] > th) {
          if (x < x0) {
            x0 = x;
          }
          if (x > x1) {
            x1 = x;
          }
          if (y < y0) {
            y0 = y;
          }
          if (y > y1) {
            y1 = y;
          }
        }
      }
    }
    if (x1 < 0 || y1 < 0) {
      return undefined;
    }
    return [x0, y0, x1, y1];
  }
}
