import { TextItem } from '../common/Constants';

/**
 * 文字外接框的几何计算：命中检测、背景块尺寸、SVG 背景矩形共用一套口径。
 * 全部使用**图像像素**坐标，与画布缩放无关。
 */
export class TextLayout {
  /** 行高相对字号的倍数（屏幕、导出、SVG 三处一致） */
  static readonly LINE_HEIGHT: number = 1.35;
  /** 背景块相对字号的水平内边距 */
  static readonly PAD_RATIO: number = 0.18;

  /**
   * 尚未渲染过的文字用字宽估算兜底：
   * 中日韩等全角字符按 1.0 字号，其余按 0.55 字号。
   */
  static estimateWidth(text: string, size: number): number {
    let w = 0;
    for (let i = 0; i < text.length; i++) {
      const code = text.charCodeAt(i);
      const fullWidth = (code >= 0x1100 && code <= 0x115f) ||
        code === 0x2329 || code === 0x232a ||
        (code >= 0x2e80 && code <= 0xa4cf) ||
        (code >= 0xac00 && code <= 0xd7a3) ||
        (code >= 0xf900 && code <= 0xfaff) ||
        (code >= 0xfe30 && code <= 0xfe6f) ||
        (code >= 0xff00 && code <= 0xff60) ||
        (code >= 0xffe0 && code <= 0xffe6);
      w += fullWidth ? size : size * 0.55;
    }
    return Math.max(size * 0.5, w);
  }

  static padOf(size: number): number {
    return Math.max(4, size * TextLayout.PAD_RATIO);
  }

  /** 外接框宽度（含背景内边距） */
  static boxW(item: TextItem): number {
    if (item.boxW > 0) {
      return item.boxW;
    }
    return TextLayout.estimateWidth(item.text, item.size) + TextLayout.padOf(item.size) * 2;
  }

  /** 外接框高度（含背景内边距） */
  static boxH(item: TextItem): number {
    return item.boxH > 0 ? item.boxH : Math.max(1, item.size * TextLayout.LINE_HEIGHT);
  }

  /**
   * 命中测试：后添加的文字在上层，所以从后往前找。
   * pad 是额外容差（图像像素），手指点选给一点余量才好点中。
   * 返回索引，未命中返回 -1。
   */
  static hitTest(items: TextItem[], ix: number, iy: number, pad: number): number {
    for (let i = items.length - 1; i >= 0; i--) {
      const item = items[i];
      if (Math.abs(ix - item.x) <= TextLayout.boxW(item) / 2 + pad &&
        Math.abs(iy - item.y) <= TextLayout.boxH(item) / 2 + pad) {
        return i;
      }
    }
    return -1;
  }

  /** #RGB / #RRGGBB -> [r,g,b]（0~255）；解析失败返回白色 */
  static hexToRgb(hex: string): number[] {
    let h = hex.trim();
    if (h.startsWith('#')) {
      h = h.substring(1);
    }
    if (h.length === 3) {
      h = h.charAt(0) + h.charAt(0) + h.charAt(1) + h.charAt(1) + h.charAt(2) + h.charAt(2);
    }
    if (h.length < 6) {
      return [255, 255, 255];
    }
    const r = parseInt(h.substring(0, 2), 16);
    const g = parseInt(h.substring(2, 4), 16);
    const b = parseInt(h.substring(4, 6), 16);
    if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) {
      return [255, 255, 255];
    }
    return [r, g, b];
  }

  /**
   * 拖动落点限位：整块文字留在图内，返回夹好的中心点 [x, y]。
   * 文字比图还大时退化为居中（半宽按图宽的一半算），不会因为上下界打架而跳走。
   */
  static clampCenter(x: number, y: number, boxW: number, boxH: number,
    imgW: number, imgH: number): number[] {
    const halfW = Math.min(boxW / 2, imgW / 2);
    const halfH = Math.min(boxH / 2, imgH / 2);
    const cx = Math.min(imgW - halfW, Math.max(halfW, x));
    const cy = Math.min(imgH - halfH, Math.max(halfH, y));
    return [cx, cy];
  }

  /**
   * 底色和字色亮度差太小就返回该换的颜色（黑/白）；够清楚返回空串。
   * 阈值 0.32 是「肉眼明显能分开」的经验值，白底白字这类会判为看不清。
   */
  static contrastOn(bgHex: string, fgHex: string): string {
    const b = TextLayout.hexToRgb(bgHex);
    const f = TextLayout.hexToRgb(fgHex);
    const bgLum = (0.299 * b[0] + 0.587 * b[1] + 0.114 * b[2]) / 255;
    const fgLum = (0.299 * f[0] + 0.587 * f[1] + 0.114 * f[2]) / 255;
    if (Math.abs(bgLum - fgLum) >= 0.32) {
      return '';
    }
    return bgLum > 0.5 ? '#000000' : '#FFFFFF';
  }

  /** 颜色 -> HSV：[h(0~360), s(0~1), v(0~1)]，用于把选中文字的颜色同步回色轮 */
  static rgbToHsv(hex: string): number[] {
    const rgb = TextLayout.hexToRgb(hex);
    const r = rgb[0] / 255;
    const g = rgb[1] / 255;
    const b = rgb[2] / 255;
    const max = Math.max(r, g, b);
    const min = Math.min(r, g, b);
    const d = max - min;
    let h = 0;
    if (d > 0) {
      if (max === r) {
        h = 60 * (((g - b) / d) % 6);
      } else if (max === g) {
        h = 60 * ((b - r) / d + 2);
      } else {
        h = 60 * ((r - g) / d + 4);
      }
    }
    if (h < 0) {
      h += 360;
    }
    const s = max <= 0 ? 0 : d / max;
    return [h, s, max];
  }
}
