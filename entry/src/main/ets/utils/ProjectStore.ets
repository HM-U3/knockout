import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { TextItem } from '../common/Constants';
import { FileUtil } from './FileUtil';

/** 作品里的一段文字（只放字段，方便 JSON 序列化） */
export class ProjectText {
  text: string = '';
  size: number = 0;
  color: string = '';
  x: number = 0;
  y: number = 0;
  bg: string = '';
  boxW: number = 0;
  boxH: number = 0;
}

/** meta.json 的结构 */
export class ProjectMeta {
  id: string = '';
  name: string = '';
  savedAt: number = 0;
  width: number = 0;
  height: number = 0;
  texts: ProjectText[] = [];
}

/** 图库列表项（不含位图，位图由页面自行解码） */
export class ProjectSummary {
  id: string = '';
  name: string = '';
  savedAt: number = 0;
  thumbPath: string = '';
}

/**
 * 作品存储：filesDir/cutout_projects/<id>/
 *   source.png  原图（重新编辑时的 RGB 来源）
 *   mask.png    当前 alpha 掩码（存进 alpha 通道）
 *   thumb.png   图库缩略图
 *   meta.json   尺寸 / 文字 / 时间
 */
export class ProjectStore {
  private static readonly DIR: string = 'cutout_projects';

  static root(filesDir: string): string {
    return filesDir + '/' + ProjectStore.DIR;
  }

  static dir(filesDir: string, id: string): string {
    return ProjectStore.root(filesDir) + '/' + id;
  }

  static sourcePath(filesDir: string, id: string): string {
    return ProjectStore.dir(filesDir, id) + '/source.png';
  }

  static maskPath(filesDir: string, id: string): string {
    return ProjectStore.dir(filesDir, id) + '/mask.png';
  }

  static thumbPath(filesDir: string, id: string): string {
    return ProjectStore.dir(filesDir, id) + '/thumb.png';
  }

  static metaPath(filesDir: string, id: string): string {
    return ProjectStore.dir(filesDir, id) + '/meta.json';
  }

  /** 作品显示名：保存时刻，如 2026-11-30 14:05 */
  static formatName(ms: number): string {
    const d = new Date(ms);
    const p = (n: number): string => (n < 10 ? '0' + n : '' + n);
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) +
      ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }

  static fromTextItem(item: TextItem): ProjectText {
    const t = new ProjectText();
    t.text = item.text;
    t.size = item.size;
    t.color = item.color;
    t.x = item.x;
    t.y = item.y;
    t.bg = item.bg;
    t.boxW = item.boxW;
    t.boxH = item.boxH;
    return t;
  }

  static toTextItem(t: ProjectText): TextItem {
    const item = new TextItem(t.text, t.size, t.color, t.x, t.y, t.bg);
    item.boxW = t.boxW;
    item.boxH = t.boxH;
    return item;
  }

  /** 写一个作品的全部文件；meta.json 最后写，避免列表读到半成品 */
  static saveProject(filesDir: string, meta: ProjectMeta, sourcePng: ArrayBuffer,
    maskPng: ArrayBuffer, thumbPng: ArrayBuffer): boolean {
    try {
      const root = ProjectStore.root(filesDir);
      if (!fileIo.accessSync(root)) {
        fileIo.mkdirSync(root, true);
      }
      const dir = ProjectStore.dir(filesDir, meta.id);
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
      if (!ProjectStore.writeFile(dir + '/source.png', sourcePng)) {
        return false;
      }
      if (!ProjectStore.writeFile(dir + '/mask.png', maskPng)) {
        return false;
      }
      if (!ProjectStore.writeFile(dir + '/thumb.png', thumbPng)) {
        return false;
      }
      return ProjectStore.writeFile(dir + '/meta.json', FileUtil.stringToBytes(JSON.stringify(meta)));
    } catch (err) {
      console.error('[ProjectStore] save failed: ' + JSON.stringify(err));
      return false;
    }
  }

  /** 列出全部作品，按保存时间倒序 */
  static list(filesDir: string): ProjectSummary[] {
    const out: ProjectSummary[] = [];
    const root = ProjectStore.root(filesDir);
    if (!fileIo.accessSync(root)) {
      return out;
    }
    let ids: string[] = [];
    try {
      ids = fileIo.listFileSync(root);
    } catch (err) {
      console.error('[ProjectStore] list failed: ' + JSON.stringify(err));
      return out;
    }
    for (let i = 0; i < ids.length; i++) {
      const meta = ProjectStore.readMeta(filesDir, ids[i]);
      if (!meta) {
        continue;
      }
      const s = new ProjectSummary();
      s.id = ids[i];
      s.name = meta.name;
      s.savedAt = meta.savedAt;
      s.thumbPath = ProjectStore.thumbPath(filesDir, ids[i]);
      out.push(s);
    }
    out.sort((a: ProjectSummary, b: ProjectSummary): number => b.savedAt - a.savedAt);
    return out;
  }

  /** 重命名：只改 meta.json 的 name，缩略图与内容不动 */
  static rename(filesDir: string, id: string, name: string): boolean {
    const meta = ProjectStore.readMeta(filesDir, id);
    if (!meta) {
      return false;
    }
    meta.name = name;
    return ProjectStore.writeFile(ProjectStore.metaPath(filesDir, id),
      FileUtil.stringToBytes(JSON.stringify(meta)));
  }

  /** 全部作品占用的字节数（遍历各作品目录下的文件） */
  static usageBytes(filesDir: string): number {
    let total = 0;
    const root = ProjectStore.root(filesDir);
    if (!fileIo.accessSync(root)) {
      return 0;
    }
    try {
      const ids = fileIo.listFileSync(root);
      for (let i = 0; i < ids.length; i++) {
        const dir = ProjectStore.dir(filesDir, ids[i]);
        const files = fileIo.listFileSync(dir);
        for (let j = 0; j < files.length; j++) {
          total += fileIo.statSync(dir + '/' + files[j]).size;
        }
      }
    } catch (err) {
      console.warn('[ProjectStore] usage failed');
    }
    return total;
  }

  /** 清空全部作品（调用方负责二次确认与列表刷新） */
  static clearAll(filesDir: string): void {
    const root = ProjectStore.root(filesDir);
    if (!fileIo.accessSync(root)) {
      return;
    }
    try {
      const ids = fileIo.listFileSync(root);
      for (let i = 0; i < ids.length; i++) {
        ProjectStore.remove(filesDir, ids[i]);
      }
    } catch (err) {
      console.error('[ProjectStore] clearAll failed: ' + JSON.stringify(err));
    }
  }

  /** 删除整个作品目录 */
  static remove(filesDir: string, id: string): boolean {    const dir = ProjectStore.dir(filesDir, id);
    if (!fileIo.accessSync(dir)) {
      return true;
    }
    try {
      fileIo.rmdirSync(dir);
      return true;
    } catch (err) {
      console.error('[ProjectStore] remove failed: ' + JSON.stringify(err));
      return false;
    }
  }

  static readMeta(filesDir: string, id: string): ProjectMeta | undefined {
    const path = ProjectStore.metaPath(filesDir, id);
    if (!fileIo.accessSync(path)) {
      return undefined;
    }
    try {
      const text = fileIo.readTextSync(path);
      const meta = JSON.parse(text) as ProjectMeta;
      if (!meta || !meta.texts) {
        return undefined;
      }
      meta.id = id;
      return meta;
    } catch (err) {
      console.error('[ProjectStore] readMeta failed: ' + JSON.stringify(err));
      return undefined;
    }
  }

  /** 解码 png 文件为 PixelMap（source / mask / thumb 共用） */
  static async decodeImage(path: string): Promise<image.PixelMap | undefined> {
    if (!fileIo.accessSync(path)) {
      return undefined;
    }
    let file: fileIo.File | undefined = undefined;
    let source: image.ImageSource | undefined = undefined;
    try {
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      source = image.createImageSource(file.fd);
      return await source.createPixelMap({
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: true
      });
    } catch (err) {
      console.error('[ProjectStore] decode failed: ' + JSON.stringify(err));
      return undefined;
    } finally {
      if (source) {
        source.release();
      }
      if (file) {
        try {
          fileIo.closeSync(file);
        } catch (err) {
          console.warn('[ProjectStore] close failed');
        }
      }
    }
  }

  private static writeFile(path: string, data: ArrayBuffer): boolean {
    let file: fileIo.File | undefined = undefined;
    try {
      file = fileIo.openSync(path,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      let written = 0;
      while (written < data.byteLength) {
        const remaining = written === 0 ? data : data.slice(written);
        const count = fileIo.writeSync(file.fd, remaining, { offset: written });
        if (count <= 0 || count > remaining.byteLength) {
          throw new Error('Incomplete project write');
        }
        written += count;
      }
      return true;
    } catch (err) {
      console.error('[ProjectStore] write failed: ' + JSON.stringify(err));
      return false;
    } finally {
      if (file) {
        try {
          fileIo.closeSync(file);
        } catch (err) {
          console.warn('[ProjectStore] close file failed');
        }
      }
    }
  }
}
