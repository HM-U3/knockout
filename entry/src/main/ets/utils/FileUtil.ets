import { picker, fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { photoAccessHelper } from '@kit.MediaLibraryKit';

export enum SaveOutcome {
  SAVED,
  CANCELLED,
  FAILED
}

/**
 * 文件保存（DocumentViewPicker / 图库）与 Base64 / UTF-8 编码。
 */
export class FileUtil {
  /**
   * 调起系统保存面板，把数据写入用户选择的位置。
   * @param fileName 建议文件名（含扩展名）
   * @param data 文件字节
   */
  static async saveData(fileName: string, data: ArrayBuffer): Promise<SaveOutcome> {
    let file: fileIo.File | undefined = undefined;
    let outcome: SaveOutcome = SaveOutcome.FAILED;
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      const uris: Array<string> = await new picker.DocumentViewPicker().save(options);
      if (!uris || uris.length === 0) {
        return SaveOutcome.CANCELLED;
      }
      file = await fileIo.open(uris[0],
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      let written = 0;
      while (written < data.byteLength) {
        const remaining = written === 0 ? data : data.slice(written);
        const count = fileIo.writeSync(file.fd, remaining, { offset: written });
        if (count <= 0 || count > remaining.byteLength) {
          throw new Error('Incomplete export write');
        }
        written += count;
      }
      outcome = SaveOutcome.SAVED;
    } catch (err) {
      console.error('[FileUtil] saveData failed: ' + JSON.stringify(err));
      outcome = SaveOutcome.FAILED;
    } finally {
      if (file) {
        try {
          fileIo.closeSync(file);
        } catch (err) {
          console.error('[FileUtil] close export file failed');
          outcome = SaveOutcome.FAILED;
        }
      }
    }
    return outcome;
  }

  /**
   * 把图片字节直接写入系统图库（需用户点击 SaveButton 安全部件获得临时授权，
   * 无需申请任何权限）。图库会自动把应用保存的图片归入以应用名命名的相册。
   * @param context Ability 上下文
   * @param title 图片标题（不含扩展名）
   * @param ext 图片扩展名，如 'png'
   * @param data 图片字节
   */
  static async saveToGallery(context: Context, title: string, ext: string, data: ArrayBuffer): Promise<SaveOutcome> {
    let file: fileIo.File | undefined = undefined;
    let outcome: SaveOutcome = SaveOutcome.FAILED;
    try {
      const helper = photoAccessHelper.getPhotoAccessHelper(context);
      const options: photoAccessHelper.CreateOptions = { title: title };
      const uri = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, ext, options);
      file = await fileIo.open(uri,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      let written = 0;
      while (written < data.byteLength) {
        const remaining = written === 0 ? data : data.slice(written);
        const count = fileIo.writeSync(file.fd, remaining, { offset: written });
        if (count <= 0 || count > remaining.byteLength) {
          throw new Error('Incomplete gallery write');
        }
        written += count;
      }
      outcome = SaveOutcome.SAVED;
    } catch (err) {
      console.error('[FileUtil] saveToGallery failed: ' + JSON.stringify(err));
      outcome = SaveOutcome.FAILED;
    } finally {
      if (file) {
        try {
          fileIo.closeSync(file);
        } catch (err) {
          console.error('[FileUtil] close gallery file failed');
          outcome = SaveOutcome.FAILED;
        }
      }
    }
    return outcome;
  }

  /** Uint8Array → Base64 字符串（SVG 内嵌图片用）。注意 encodeToStringSync 是实例方法 */
  static toBase64(u8: Uint8Array): string {
    return new util.Base64Helper().encodeToStringSync(u8);
  }

  /**
   * 字符串 → UTF-8 字节的 ArrayBuffer（SVG 写出用）。
   * 不走 Uint8Array.buffer：ArkTS 的结构类型规则不认 ArrayBufferLike → ArrayBuffer 的赋值，
   * 这里显式拷贝进新建的 ArrayBuffer。
   */
  static stringToBytes(s: string): ArrayBuffer {
    const u8 = new util.TextEncoder().encodeInto(s);
    const ab = new ArrayBuffer(u8.length);
    const view = new Uint8Array(ab);
    for (let i = 0; i < u8.length; i++) {
      view[i] = u8[i];
    }
    return ab;
  }
}
