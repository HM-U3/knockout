/**
 * 全局常量与跨页面数据键
 */
export class AppKeys {
  /** IndexPage -> EditorPage 传递的待编辑原图 PixelMap */
  static readonly PENDING_IMAGE: string = 'pendingCutoutImage';
  /** IndexPage -> EditorPage 传递的待继续编辑作品 id */
  static readonly PENDING_PROJECT: string = 'pendingCutoutProject';
  /** 隐私同意标记 */
  static readonly PRIVACY_ACCEPTED: string = 'privacyAccepted';
}

/** 工具：0=橡皮擦（清 alpha），1=恢复笔（还原 alpha），2=文字（画布点按插入文字） */
export class CutoutTool {
  static readonly ERASE: number = 0;
  static readonly RESTORE: number = 1;
  static readonly TEXT: number = 2;
}

/** 笔刷形状：圆形（切比雪夫以外的欧氏距离）/ 方形（切比雪夫距离，正方形笔迹） */
export class BrushShape {
  static readonly CIRCLE: number = 0;
  static readonly SQUARE: number = 1;
}

/**
 * 画布上的一段文字。x / y 是**图像像素**坐标（文字中心），
 * 颜色为 #RRGGBB，size 是图像像素字号 —— 这样缩放画布时文字跟着走，
 * 导出的结果也和屏幕上看到的一致。
 */
export class TextItem {
  text: string;
  size: number;
  color: string;
  x: number;
  y: number;
  /** 文字底色；空字符串表示不画背景（导出 PNG / SVG 同样遵守） */
  bg: string;
  /** 渲染时缓存的文字外接框（图像像素），供点选命中与 SVG 背景使用；0 表示尚未测量 */
  boxW: number;
  boxH: number;

  constructor(text: string, size: number, color: string, x: number, y: number, bg: string = '') {
    this.text = text;
    this.size = size;
    this.color = color;
    this.x = x;
    this.y = y;
    this.bg = bg;
    this.boxW = 0;
    this.boxH = 0;
  }
}

/** 导出格式 */
export class ExportFormat {
  static readonly PNG: number = 0;
  static readonly SVG: number = 1;
}

/** SVG 矢量模式 */
export class SvgMode {
  static readonly CLIP_IMAGE: number = 0;
  static readonly SOLID: number = 1;
}

/**
 * 导出文件名前缀。
 * 放在这里而不是 string.json：ArkTS 不允许把 $r() 资源直接当 string 用
 * （ResourceStr 含 Resource，强转 string 会被 arkts 规则拒绝），而文件名必须拼字符串。
 */
export const FILE_NAME_PREFIX: string = '抠图_';
