import { image } from '@kit.ImageKit';
import { LengthMetricsUnit } from '@kit.ArkUI';
import { BrushShape, CutoutTool, ExportFormat, SvgMode, TextItem, AppKeys, FILE_NAME_PREFIX } from '../common/Constants';
import { SegUtil } from '../utils/SegUtil';
import { MaskEngine } from '../utils/MaskEngine';
import { PixelComposer } from '../utils/PixelComposer';
import { Vectorizer } from '../utils/Vectorizer';
import { FileUtil, SaveOutcome } from '../utils/FileUtil';
import { TextLayout } from '../utils/TextLayout';
import { TextRaster } from '../utils/TextRaster';
import { ProjectMeta, ProjectStore } from '../utils/ProjectStore';

/** 撤销栈里的一步：1=笔迹（交给 MaskEngine），2=文字（交给 texts 数组） */
const STEP_STROKE: number = 1;
const STEP_TEXT: number = 2;

/**
 * 文字交互态：未激活（等用户点图片）/ 编辑中（含刚点出来还没输入的新文字）。
 * 新建的文字一诞生就是列表里的真对象，输入即生效，所以不再需要「待提交」这个中间态。
 */
const TEXT_IDLE: number = 0;
const TEXT_EDIT: number = 2;

/** SVG 内嵌位图的最大边：base64 把体积放大约 1.33 倍，几 MB 的 SVG 很多看图器会直接放弃 → 空白 */
const SVG_EMBED_MAX: number = 1200;

/** 一份 RGBA 像素块 + 尺寸（降采样结果用） */
class RGBAImage {
  data: Uint8Array;
  w: number;
  h: number;

  constructor(data: Uint8Array, w: number, h: number) {
    this.data = data;
    this.w = w;
    this.h = h;
  }
}

/** 一段文字光栅化后的像素块（直通 alpha RGBA），用于叠进导出图 */
class TextPatch {
  x: number;
  y: number;
  w: number;
  h: number;
  data: Uint8Array;

  constructor(x: number, y: number, w: number, h: number, data: Uint8Array) {
    this.x = x;
    this.y = y;
    this.w = w;
    this.h = h;
    this.data = data;
  }
}

/** All editing, preview, loupe and export read the same image-space alpha mask. */
@Entry
@Component
struct EditorPage {
  @StorageLink('safeTop') private safeTop: number = 0;
  @StorageLink('safeBottom') private safeBottom: number = 0;
  @StorageLink('safeLeft') private safeLeft: number = 0;
  @StorageLink('safeRight') private safeRight: number = 0;

  private static readonly CHECKER_A: string = '#2E3B35';
  private static readonly CHECKER_B: string = '#25312C';
  /** 放大窗相对画布的最大放大倍数（小笔刷时的观感） */
  private static readonly LOUPE_MAX_MAG: number = 3;
  /** 笔刷很大时优先保住的最小放大倍数：窗格先长大，长到上限才继续降倍 */
  private static readonly LOUPE_MIN_MAG: number = 1.5;
  /** 笔刷圈直径最多占放大窗边长的比例：保证边缘永远看得见 */
  private static readonly LOUPE_FILL: number = 0.70;
  /** 放大窗边长上限（vp），笔刷很大时可以长大到这个尺寸 */
  private static readonly LOUPE_MAX_SIDE: number = 200;
  /** 双指缩放的柔性死区：两指间距变化在此范围内只平移不缩放，避免平移时画面漂移 */
  private static readonly PINCH_DEAD_ZONE: number = 0.06;
  /** 文字颜色预设（含纯黑/纯白，色轮给不了黑） */
  private static readonly TEXT_PRESETS: string[] =
    ['#FFFFFF', '#000000', '#FF3B30', '#FFCC00', '#34C759', '#32ADE6', '#0A84FF', '#AF52DE'];
  /** 文字背景预设色块（白/黑在最前，其余为常用纯色） */
  private static readonly TEXT_BG_PRESETS: string[] =
    ['#FFFFFF', '#000000', '#FFCC00', '#FF9500', '#FF3B30', '#34C759', '#32ADE6', '#AF52DE'];
  /** 字号上限（图像像素） */
  private static readonly TEXT_SIZE_MAX: number = 320;
  private static readonly TEXT_SIZE_MIN: number = 12;
  /** 新建文字的默认字号（图像像素）：300 封顶，手机上默认就是大字 */
  private static readonly TEXT_SIZE_DEFAULT: number = 300;
  /** 默认字号按「一行排几个全角字」折算，小图才不会被一个字号顶满画面 */
  private static readonly TEXT_FIT_CHARS: number = 6;

  @State tool: number = CutoutTool.ERASE;
  @State brush: number = 16;
  @State busy: boolean = false;
  @State busyText: ResourceStr = $r('app.string.loading_ai');
  @State canUndo: boolean = false;
  @State canRedo: boolean = false;
  @State opCount: number = 0;
  @State hasImage: boolean = false;
  @State compare: boolean = false;
  @State showExport: boolean = false;
  @State exportFormat: number = ExportFormat.PNG;
  @State svgMode: number = SvgMode.CLIP_IMAGE;
  @State simplify: number = 1.5;
  @State viewportLabel: string = '100%';
  /** 横屏平板双栏布局：左侧画布 + 右侧工具栏 */
  @State wide: boolean = false;
  /** 右侧工具栏宽度（vp），画布占剩余空间，因此左侧始终更大 */
  @State panelW: number = 344;

  // ---- 笔刷形状 ----
  @State brushShape: number = BrushShape.CIRCLE;

  // ---- 文字 ----
  /** 文字参数内联在右侧 / 底部工具栏里，不再单独弹窗 */
  @State textDraft: string = '';
  /** 图像像素字号 */
  @State textSize: number = 64;
  @State textColor: string = '#FFFFFF';
  /** 文字底色（'' = 无背景） */
  @State textBg: string = '';
  /** 文字交互态：TEXT_IDLE（等用户点图片）/ TEXT_EDIT（编辑中，含刚点出来还没输入的新文字） */
  @State textMode: number = TEXT_IDLE;
  /** 当前选中的文字索引，-1 表示没有选中 */
  @State selTextIndex: number = -1;
  /** 色轮当前 HSV（H:0~360, S:0~1, V:0~1） */
  @State wheelH: number = 0;
  @State wheelS: number = 0;
  @State wheelV: number = 1;
  /** 背景色轮自己的 HSV（与字色轮互不影响） */
  @State bgH: number = 0;
  @State bgS: number = 0;
  @State bgV: number = 1;
  /** 当前已添加的文字条数（驱动按钮可用状态） */
  @State textCount: number = 0;
  /** 正在色轮上取色：此时禁掉外层参数列表的滚动，否则调色会把列表一起拖着滑 */
  @State wheelDrag: boolean = false;

  // Explicit vp contexts: touch positions and destination rectangles share one unit.
  private checkerCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true), LengthMetricsUnit.DEFAULT);
  private baseCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true), LengthMetricsUnit.DEFAULT);
  private ringCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true), LengthMetricsUnit.DEFAULT);
  /** 文字层：叠在图像之上、放大镜之下，按当前缩放实时重排，所以放大也清晰 */
  private textCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true), LengthMetricsUnit.DEFAULT);
  /** 文字浮层里的色轮 */
  private colorCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true), LengthMetricsUnit.DEFAULT);
  /** 背景色轮（第二套色轮，和字色轮互不干扰） */
  private bgColorCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true), LengthMetricsUnit.DEFAULT);
  private areaW: number = 0;
  private areaH: number = 0;
  private unit: number = 1;
  private canvasReady: boolean = false;
  private loupeSize: number = 132;
  private srcPm: image.PixelMap | undefined = undefined;
  private origPm: image.PixelMap | undefined = undefined;
  private previewPm: image.PixelMap | undefined = undefined;
  private loupePm: image.PixelMap | undefined = undefined;
  private loupePmSide: number = 0;
  private sourceRGBA: Uint8Array = new Uint8Array(0);
  private previewBuffer: ArrayBuffer = new ArrayBuffer(0);
  private previewBytes: Uint8Array = new Uint8Array(0);
  private imgW: number = 0;
  private imgH: number = 0;
  private engine: MaskEngine = new MaskEngine();
  /** 已添加的文字（按叠放顺序） */
  private texts: TextItem[] = [];
  /** 撤销掉的文字；重做时按原顺序放回 */
  private textRedo: TextItem[] = [];
  /** 统一的操作栈：笔迹与文字共用一套撤销/重做，顺序不会错乱 */
  private opLog: number[] = [];
  private redoLog: number[] = [];
  /** 文字工具：按下先记录落点，抬起且始终单指时才处理（选中已有文字 / 在该位置新建） */
  private textTapX: number = 0;
  private textTapY: number = 0;
  private textTapPending: boolean = false;
  /** 拖动文字：按下时命中的索引（-1 = 不在拖动），以及起点快照 */
  private dragIndex: number = -1;
  private dragMoved: boolean = false;
  private dragOriginX: number = 0;
  private dragOriginY: number = 0;
  private wheelReady: boolean = false;
  /** 字号是否已按当前图像尺寸初始化过；只初始化一次，之后尊重用户设置 */
  private textSizeInit: boolean = false;
  /** 松开色轮后延迟解锁列表滚动的定时器 */
  private wheelUnlockTimer: number = -1;
  private disposed: boolean = false;
  /** 当前作品 id（从图库打开或首次保存后才有），再次保存会覆盖同一个作品 */
  private projectId: string = '';
  private segmentationRunning: boolean = false;
  private viewS: number = 1;
  private viewOx: number = 0;
  private viewOy: number = 0;
  private fitS: number = 1;
  private touches: Map<number, number[]> = new Map<number, number[]>();
  private strokeActive: boolean = false;
  private strokeId: number = -1;
  private lastStrokeX: number = 0;
  private lastStrokeY: number = 0;
  private activeRadius: number = 16;
  private pinchDist: number = 0;
  private pinchMidX: number = 0;
  private pinchMidY: number = 0;
  private pinchActive: boolean = false;
  /** 本次手势起始的两指间距与缩放，缩放以它为基准（配合死区，避免逐帧累积漂移） */
  private pinchBaseDist: number = 0;
  private pinchBaseS: number = 1;
  /** 当前笔画改动的图像坐标包围盒，用于撤销时只重绘这一块（避免整图重算造成卡顿） */
  private dirtyX0: number = 0;
  private dirtyY0: number = 0;
  private dirtyX1: number = -1;
  private dirtyY1: number = -1;

  aboutToAppear(): void {
    this.disposed = false;
    const projectId = AppStorage.get<string>(AppKeys.PENDING_PROJECT);
    if (projectId) {
      // 从图库打开已有作品：直接恢复原图 + 掩码 + 文字，不重新跑 AI
      AppStorage.delete(AppKeys.PENDING_PROJECT);
      AppStorage.delete(AppKeys.PENDING_IMAGE);
      this.openProject(projectId);
      return;
    }
    this.projectId = '';
    const pm = AppStorage.get<image.PixelMap>(AppKeys.PENDING_IMAGE);
    if (!pm) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_pick_failed'), duration: 2000 });
      this.getUIContext().getRouter().back();
      return;
    }
    AppStorage.delete(AppKeys.PENDING_IMAGE);
    this.origPm = pm;
    this.runAiSegmentation();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    if (this.wheelUnlockTimer >= 0) {
      clearTimeout(this.wheelUnlockTimer);
      this.wheelUnlockTimer = -1;
    }
    this.touches.clear();
    this.engine.cancelStroke();
    // Core Vision still owns the input until its promise settles.
    if (!this.segmentationRunning) {
      this.releaseImages();
    }
  }

  private releaseImages(): void {
    const original = this.origPm;
    const segmented = this.srcPm;
    const preview = this.previewPm;
    const loupe = this.loupePm;
    this.origPm = undefined;
    this.srcPm = undefined;
    this.previewPm = undefined;
    this.loupePm = undefined;
    this.loupePmSide = 0;
    this.sourceRGBA = new Uint8Array(0);
    this.previewBuffer = new ArrayBuffer(0);
    this.previewBytes = new Uint8Array(0);
    this.releasePixelMap(preview);
    this.releasePixelMap(loupe);
    if (segmented !== original) {
      this.releasePixelMap(segmented);
    }
    this.releasePixelMap(original);
  }

  private releasePixelMap(pm: image.PixelMap | undefined): void {
    if (pm) {
      pm.release().catch(() => { console.warn('[Editor] PixelMap release failed'); });
    }
  }

  private rgbSource(): image.PixelMap | undefined {
    return this.origPm;
  }

  private async runAiSegmentation(): Promise<void> {
    const src = this.origPm;
    if (!src || this.busy || this.disposed) {
      return;
    }
    this.cancelStroke();
    this.touches.clear();
    this.pinchActive = false;
    this.compare = false;
    if (!SegUtil.supported()) {
      if (!this.hasImage) {
        this.useManualFallback();
      }
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.tip_unsupported'), duration: 3000 });
      return;
    }
    this.busy = true;
    this.segmentationRunning = true;
    this.busyText = $r('app.string.loading_ai');
    try {
      const res = await SegUtil.runSegmentation(src);
      if (this.disposed) {
        if (res.fg !== src && res.fg !== this.srcPm) {
          this.releasePixelMap(res.fg);
        }
        return;
      }
      if (!res.ok || !res.fg || !res.alpha) {
        if (!this.hasImage) {
          this.useManualFallback();
        }
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_ai_failed'), duration: 2500 });
        return;
      }
      const previous = this.srcPm;
      this.srcPm = res.fg;
      if (previous !== src && previous !== res.fg) {
        this.releasePixelMap(previous);
      }
      this.prepareDocument(res.alpha);
      this.getUIContext().getPromptAction().showToast({
        message: res.code === 5 ? $r('app.string.toast_ai_manual') : $r('app.string.toast_ai_done'), duration: 2500
      });
    } catch (err) {
      console.error('[Editor] segmentation failed: ' + JSON.stringify(err));
      if (!this.disposed) {
        if (!this.hasImage) {
          this.useManualFallback();
        }
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_ai_failed'), duration: 2500 });
      }
    } finally {
      this.segmentationRunning = false;
      if (this.disposed) {
        this.releaseImages();
      } else {
        this.busy = false;
      }
    }
  }

  private useManualFallback(): void {
    const src = this.origPm;
    if (!src) {
      return;
    }
    if (this.srcPm !== src) {
      this.releasePixelMap(this.srcPm);
    }
    this.srcPm = src;
    const info = src.getImageInfoSync();
    this.prepareDocument(SegUtil.extractAlpha(SegUtil.readRGBA(src), info.size.width, info.size.height));
  }

  private prepareDocument(initialAlpha: Uint8Array): void {
    const original = this.origPm;
    if (!original) {
      return;
    }
    const info = original.getImageInfoSync();
    this.imgW = info.size.width;
    this.imgH = info.size.height;
    this.sourceRGBA = PixelComposer.straightRGBA(SegUtil.readRGBA(original), info.alphaType === image.AlphaType.PREMUL);
    const sourceAlpha = SegUtil.extractAlpha(this.sourceRGBA, this.imgW, this.imgH);
    this.engine.init(this.imgW, this.imgH, initialAlpha, sourceAlpha);
    this.texts = [];
    this.textRedo = [];
    this.opLog = [];
    this.redoLog = [];
    this.textCount = 0;
    this.previewBuffer = new ArrayBuffer(this.imgW * this.imgH * 4);
    this.previewBytes = new Uint8Array(this.previewBuffer);
    this.previewBytes.set(this.sourceRGBA);
    this.releasePixelMap(this.previewPm);
    this.previewPm = undefined;
    this.hasImage = true;
    this.syncOpState();
    this.fitView();
    this.replayAll();
  }

  private fitView(): void {
    if (this.areaW <= 0 || this.areaH <= 0 || this.imgW <= 0 || this.imgH <= 0) {
      return;
    }
    this.fitS = Math.min(this.areaW / this.imgW, this.areaH / this.imgH) * 0.90;
    this.viewS = this.fitS;
    this.viewOx = (this.areaW - this.imgW * this.viewS) / 2;
    this.viewOy = (this.areaH - this.imgH * this.viewS) / 2;
    this.viewportLabel = '100%';
  }

  // 「100%」适配按钮已随 2026-10-27 面板精简一并移除（不再有 UI 入口）；
  // 方法保留，将来要加「双击画面回正」之类的入口可直接复用。
  private onFitView(): void {
    this.cancelStroke();
    this.fitView();
    this.redrawBase();
  }

  /**
   * 单轴偏移限位。
   * - 图比视口大：允许越过边界 pad 的余量（拖到边缘不会立刻「顶住」）
   * - 图比视口小：不再强制居中（原来那样会导致该方向完全无法平移，竖图在横屏画布里
   *   只有上下能拖、左右拖不动），改为允许在视口内自由拖动，最远把图边贴到视口边
   */
  private clampAxis(offset: number, size: number, viewport: number, pad: number): number {
    if (size <= viewport) {
      const hi = Math.max(0, viewport - size);
      return Math.min(hi, Math.max(0, offset));
    }
    return Math.min(pad, Math.max(viewport - size - pad, offset));
  }

  private clampView(): void {
    const dw = this.imgW * this.viewS;
    const dh = this.imgH * this.viewS;
    // 越过边界的余量按视口比例给（原来固定 48vp，大屏上几乎没有回旋空间，拖到边缘就「顶住」了）
    const padX = Math.max(48, this.areaW * 0.25);
    const padY = Math.max(48, this.areaH * 0.25);
    this.viewOx = this.clampAxis(this.viewOx, dw, this.areaW, padX);
    this.viewOy = this.clampAxis(this.viewOy, dh, this.areaH, padY);
    const label = Math.round(this.viewS / this.fitS * 100) + '%';
    if (label !== this.viewportLabel) {
      this.viewportLabel = label;
    }
  }

  private toImageX(vpX: number): number {
    return (vpX - this.viewOx) / this.viewS;
  }

  private toImageY(vpY: number): number {
    return (vpY - this.viewOy) / this.viewS;
  }

  private refreshUnit(): void {
    // Canvas width and touch x/y are already vp in DEFAULT mode. Never infer DPR here.
    this.unit = 1;
  }

  private drawChecker(): void {
    const ctx = this.checkerCtx;
    const cw = ctx.width;
    const ch = ctx.height;
    ctx.clearRect(0, 0, cw, ch);
    const cell = 12;
    for (let y = 0; y < ch; y += cell) {
      for (let x = 0; x < cw; x += cell) {
        ctx.fillStyle = (Math.floor(x / cell) + Math.floor(y / cell)) % 2 === 0 ? EditorPage.CHECKER_A : EditorPage.CHECKER_B;
        ctx.fillRect(x, y, cell, cell);
      }
    }
  }

  private redrawBase(): void {
    if (!this.canvasReady || this.disposed) {
      return;
    }
    const ctx = this.baseCtx;
    // 同 drawTextLayer：clearRect 的尺寸单位不可靠，用超大矩形清干净
    const d = Math.max(1, this.dens());
    ctx.clearRect(-8192, -8192, ctx.width * d + 16384, ctx.height * d + 16384);
    const pm = this.compare ? this.origPm : this.previewPm;
    if (this.hasImage && pm) {
      // Five-argument drawImage avoids source-pixel/vp crop ambiguities at non-1 DPR.
      ctx.drawImage(pm, this.viewOx, this.viewOy, this.imgW * this.viewS, this.imgH * this.viewS);
    }
    // 文字单独一层：按当前缩放重排，放大后依然锐利；对比原图时也不显示
    this.drawTextLayer();
  }

  /**
   * 重画文字层：把 texts 里每一条按当前 viewS 重排，所以放大不发虚。
   * 新建的文字也在 texts 里（还没输入时画成准星），因此「输入即添加」不需要额外的草稿层。
   */
  private drawTextLayer(): void {
    const ctx = this.textCtx;
    if (ctx.width <= 0 || ctx.height <= 0) {
      return;
    }
    // clearRect 的矩形尺寸在不同版本上可能按物理像素解释（画布坐标却是 vp），
    // 于是「按 vp 尺寸清」只清掉左上角 1/dens 的区域，拖动/夹取后的旧文字会留成重影。
    // 直接用远大于画布的矩形，不依赖单位语义。
    const d = Math.max(1, this.dens());
    ctx.clearRect(-8192, -8192, ctx.width * d + 16384, ctx.height * d + 16384);
    if (!this.hasImage || this.compare) {
      return;
    }
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    for (let i = 0; i < this.texts.length; i++) {
      const selected = this.textMode !== TEXT_IDLE && i === this.selTextIndex;
      this.paintText(ctx, this.texts[i], selected);
    }
  }

  /**
   * 屏幕密度（1vp = 多少物理像素）。
   * Canvas 的 `font` 尺寸字符串按**物理像素**解释，而 fillText/measureText 的坐标是 vp，
   * 所以字号必须先乘密度，才能和「图像像素 × viewS」这套 vp 坐标对上。
   */
  private dens(): number {
    let d = 1;
    try {
      d = this.getUIContext().vp2px(1);
    } catch (err) {
      d = 1;
    }
    return d > 0.1 ? d : 1;
  }

  /**
   * 画一条文字（底色块 + 文字本体），并把外接框缓存回 item（图像像素）。
   * selected 时加虚线框；内容还是空的时候（新点出来的）只画一个落点准星。
   */
  private paintText(ctx: CanvasRenderingContext2D, item: TextItem, selected: boolean): void {
    const px = Math.max(1, item.size * this.viewS);
    // 坑：Canvas 的 font 尺寸按**物理像素**解释，而绘制坐标是 vp —— 直接写 vp 数值，
    // 屏幕上画的字只有导出的 1/dens（这里约 0.45 倍），于是「屏幕放得下、导出被图边界切掉」，
    // 外观偏差之外还会让 boxW 偏窄、拖动限位失效。乘上密度后屏幕与导出同口径。
    ctx.font = (px * this.dens()).toFixed(1) + 'px sans-serif';
    const body = item.text.length > 0 ? item.text : ' ';
    const measured = ctx.measureText(body).width;
    const padX = TextLayout.padOf(item.size) * this.viewS;
    const boxW = Math.max(measured + padX * 2, px * 0.6);
    const boxH = Math.max(px * TextLayout.LINE_HEIGHT, 4);
    // 缓存成图像像素，点选命中与 SVG 背景都用这个口径
    item.boxW = boxW / this.viewS;
    item.boxH = boxH / this.viewS;
    const cx = item.x * this.viewS + this.viewOx;
    const cy = item.y * this.viewS + this.viewOy;
    // 只画在图片范围内：导出时超出图外的部分本来就会被裁掉，屏幕上不裁就会
    // 「屏幕看着放得下、导出却少一个字」。裁掉之后所见即所得。
    ctx.save();
    ctx.beginPath();
    ctx.rect(this.viewOx, this.viewOy, this.imgW * this.viewS, this.imgH * this.viewS);
    ctx.clip();
    if (item.bg.length > 0 && item.text.length > 0) {
      ctx.fillStyle = item.bg;
      ctx.beginPath();
      ctx.roundRect(cx - boxW / 2, cy - boxH / 2, boxW, boxH, Math.min(12, boxH * 0.22));
      ctx.fill();
    }
    ctx.fillStyle = item.color;
    ctx.fillText(item.text.length > 0 ? item.text : '', cx, cy);
    ctx.restore();
    if (selected) {
      ctx.strokeStyle = 'rgba(201,242,123,0.9)';
      ctx.lineWidth = 1.5;
      ctx.setLineDash([5, 4]);
      ctx.beginPath();
      ctx.roundRect(cx - boxW / 2 - 3, cy - boxH / 2 - 3, boxW + 6, boxH + 6,
        Math.min(14, boxH * 0.24));
      ctx.stroke();
      ctx.setLineDash([]);
      if (item.text.length === 0) {
        // 空的新文字：画一个准星，提示「文字会落在这里」
        ctx.strokeStyle = 'rgba(201,242,123,0.95)';
        ctx.lineWidth = 1.5;
        ctx.beginPath();
        ctx.moveTo(cx - 10, cy);
        ctx.lineTo(cx + 10, cy);
        ctx.moveTo(cx, cy - 10);
        ctx.lineTo(cx, cy + 10);
        ctx.stroke();
      }
    }
  }

  private replayAll(): void {
    if (!this.hasImage || this.disposed) {
      return;
    }
    this.updatePreviewRegion(0, 0, this.imgW - 1, this.imgH - 1, 0);
    this.redrawBase();
  }

  private updatePreviewRegion(ax: number, ay: number, bx: number, by: number, radius: number): void {
    const alpha = this.engine.alphaRef();
    const x0 = Math.max(0, Math.floor(Math.min(ax, bx) - radius));
    const y0 = Math.max(0, Math.floor(Math.min(ay, by) - radius));
    const x1 = Math.min(this.imgW - 1, Math.ceil(Math.max(ax, bx) + radius));
    const y1 = Math.min(this.imgH - 1, Math.ceil(Math.max(ay, by) + radius));
    for (let y = y0; y <= y1; y++) {
      for (let x = x0; x <= x1; x++) {
        const index = y * this.imgW + x;
        this.previewBytes[index * 4 + 3] = alpha[index];
      }
    }
    if (!this.previewPm) {
      // API 10+: explicit format and alpha semantics
      this.previewPm = image.createPixelMapSync(this.previewBuffer, {
        size: { width: this.imgW, height: this.imgH },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        alphaType: image.AlphaType.UNPREMUL,
        editable: true
      });
    } else {
      this.previewPm.writeBufferToPixelsSync(this.previewBuffer);
    }
  }

  private clearRing(): void {
    this.ringCtx.clearRect(0, 0, this.ringCtx.width, this.ringCtx.height);
  }

  private drawLoupe(vpX: number, vpY: number): void {
    if (!this.hasImage || this.sourceRGBA.length === 0) {
      return;
    }
    // 笔刷在画布上的半径（vp）。放大窗随笔刷长大、倍数随笔刷收窄，
    // 保证笔刷圈整圈始终落在窗内，不会「边缘跑出放大镜」。
    const brushDisp = Math.max(2, this.activeRadius * this.viewS);
    // 画布实际尺寸与布局尺寸可能不一致（有过历史重排），取较小值保证窗格不会画到可视区外
    const cw = this.ringCtx.width > 0 ? this.ringCtx.width : this.areaW;
    const ch = this.ringCtx.height > 0 ? this.ringCtx.height : this.areaH;
    const limW = this.areaW > 0 ? Math.min(cw, this.areaW) : cw;
    const limH = this.areaH > 0 ? Math.min(ch, this.areaH) : ch;
    const cap = Math.max(120, Math.min(EditorPage.LOUPE_MAX_SIDE, limW - 24, limH - 24));
    // 先尽量把窗格长大，把「整圈 + 至少 1.5 倍放大」都装进去
    const keepMag = brushDisp * 2 * EditorPage.LOUPE_MIN_MAG / EditorPage.LOUPE_FILL;
    const displaySide = Math.min(cap, Math.max(this.loupeSize, keepMag));
    if (displaySide < 48) {
      return;
    }
    const mag = Math.min(EditorPage.LOUPE_MAX_MAG,
      Math.max(0.25, displaySide * EditorPage.LOUPE_FILL * 0.5 / brushDisp));
    const side = Math.round(displaySide);
    const span = displaySide / Math.max(this.viewS * mag, 0.0001);
    const pixels = PixelComposer.loupe(this.sourceRGBA, this.engine.alphaRef(), this.imgW, this.imgH,
      this.toImageX(vpX), this.toImageY(vpY), span, side);
    if (!this.loupePm || this.loupePmSide !== side) {
      // 边长随笔刷变化时重建，旧图先释放，避免内存堆积
      this.releasePixelMap(this.loupePm);
      this.loupePm = image.createPixelMapSync(pixels, {
        size: { width: side, height: side },
        srcPixelFormat: image.PixelMapFormat.RGBA_8888,
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        alphaType: image.AlphaType.OPAQUE,
        editable: true
      });
      this.loupePmSide = side;
    } else {
      this.loupePm.writeBufferToPixelsSync(pixels);
    }
    // 放大窗贴着手指放：默认在触点正上方，上方放不下就翻到下方，
    // 再按画布边界夹一次。留出 24vp + 笔刷半径的间距，保证不压住笔刷圈本身。
    // （早期版本把窗格固定在画布对角，画布一变宽就离手指太远，等于看不见细节。）
    const gap = 24 + brushDisp;
    let ly = vpY - displaySide - gap;
    if (ly < 8) {
      ly = vpY + gap;
    }
    ly = Math.min(Math.max(8, ly), Math.max(8, limH - displaySide - 8));
    const lx = Math.min(Math.max(8, vpX - displaySide / 2), Math.max(8, limW - displaySide - 8));
    const ctx = this.ringCtx;
    const corner = Math.max(12, Math.round(displaySide * 0.135));
    ctx.save();
    ctx.beginPath();
    ctx.roundRect(lx, ly, displaySide, displaySide, corner);
    ctx.clip();
    ctx.drawImage(this.loupePm, lx, ly, displaySide, displaySide);
    ctx.restore();
    ctx.beginPath();
    ctx.roundRect(lx, ly, displaySide, displaySide, corner);
    ctx.strokeStyle = '#C9F27B';
    ctx.lineWidth = 2;
    ctx.stroke();
    ctx.save();
    ctx.beginPath();
    ctx.roundRect(lx, ly, displaySide, displaySide, corner);
    ctx.clip();
    // 窗内笔刷轮廓与画布上的轮廓严格同比例：半径 = 画布半径 × 窗内放大倍数
    const ringR = brushDisp * mag;
    this.traceBrush(ctx, lx + displaySide / 2, ly + displaySide / 2, ringR);
    ctx.strokeStyle = 'rgba(255,255,255,0.85)';
    ctx.lineWidth = 1.5;
    ctx.stroke();
    ctx.fillStyle = '#FFFFFF';
    const cross = Math.max(8, Math.round(displaySide * 0.05));
    ctx.fillRect(lx + displaySide / 2 - cross, ly + displaySide / 2 - 0.5, cross * 2, 1);
    ctx.fillRect(lx + displaySide / 2 - 0.5, ly + displaySide / 2 - cross, 1, cross * 2);
    ctx.restore();
  }

  /** 按当前笔刷形状描出轮廓：圆形用 arc，方形用 rect（画笔迹即真实形状） */
  private traceBrush(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number): void {
    ctx.beginPath();
    if (this.brushShape === BrushShape.SQUARE) {
      const side = r * 2;
      ctx.rect(cx - r, cy - r, side, side);
    } else {
      ctx.arc(cx, cy, r, 0, Math.PI * 2);
    }
  }

  private drawRing(vpX: number, vpY: number): void {
    this.clearRing();
    const ctx = this.ringCtx;
    const radius = Math.max(3, this.activeRadius * this.viewS);
    this.traceBrush(ctx, vpX, vpY, radius);
    ctx.strokeStyle = 'rgba(0,0,0,0.7)';
    ctx.lineWidth = 3;
    ctx.stroke();
    ctx.strokeStyle = '#FFFFFF';
    ctx.lineWidth = 1.5;
    ctx.stroke();
    this.drawLoupe(vpX, vpY);
  }

  private touchPosition(touch: TouchObject): number[] {
    // TouchObject.x/y 已是相对当前组件的局部坐标（vp），DPI 一致时可直接使用
    return [touch.x, touch.y];
  }

  private updateTouches(ev: TouchEvent): void {
    this.touches.clear();
    for (let i = 0; i < ev.touches.length; i++) {
      const touch = ev.touches[i];
      this.touches.set(touch.id, this.touchPosition(touch));
    }
    for (let i = 0; i < ev.changedTouches.length; i++) {
      const touch = ev.changedTouches[i];
      this.touches.set(touch.id, this.touchPosition(touch));
    }
  }

  private onCanvasTouch(ev: TouchEvent): void {
    if (!this.hasImage || this.busy || this.compare || this.disposed) {
      return;
    }
    if (ev.type === TouchType.Cancel) {
      this.cancelStroke();
      this.touches.clear();
      this.pinchActive = false;
      this.pinchDist = 0;
      this.textTapPending = false;
      this.endTextDrag();
      return;
    }
    this.updateTouches(ev);
    if (ev.type === TouchType.Up) {
      for (let i = 0; i < ev.changedTouches.length; i++) {
        const touch = ev.changedTouches[i];
        if (this.strokeActive && touch.id === this.strokeId) {
          // An UP can contain the only sample after DOWN; never drop the final segment.
          this.extendStroke();
          this.endStroke();
        }
        this.touches.delete(touch.id);
      }
      if (this.touches.size < 2) {
        this.pinchDist = 0;
      }
      if (this.touches.size === 0) {
        this.pinchActive = false;
        this.clearRing();
        // 单指抬起才算一次「点画布」，双指手势期间不会落字
        this.finishTextTap();
      }
      return;
    }
    if (this.touches.size >= 2) {
      if (this.strokeActive) {
        this.cancelStroke();
      }
      // 第二根手指加入 → 这是缩放手势，不是点画布 / 拖文字
      this.textTapPending = false;
      this.endTextDrag();
      this.handlePinch();
      return;
    }
    if (this.pinchActive) {
      return; // Do not paint with the remaining finger after a pinch.
    }
    if (ev.type === TouchType.Down && this.touches.size === 1) {
      if (this.tool === CutoutTool.TEXT) {
        // 文字工具不落笔：只记落点，抬起时判断是点选还是新建（按下命中文字则是拖动）
        this.beginTextTap();
      } else {
        this.beginStroke();
      }
    } else if (ev.type === TouchType.Move) {
      if (this.strokeActive) {
        this.extendStroke();
      } else if (this.dragIndex >= 0 && this.tool === CutoutTool.TEXT) {
        this.dragText();
      }
    }
  }

  private resetDirty(): void {
    this.dirtyX0 = 0;
    this.dirtyY0 = 0;
    this.dirtyX1 = -1;
    this.dirtyY1 = -1;
  }

  private markDirty(ax: number, ay: number, bx: number, by: number, radius: number): void {
    const x0 = Math.max(0, Math.floor(Math.min(ax, bx) - radius - 2));
    const y0 = Math.max(0, Math.floor(Math.min(ay, by) - radius - 2));
    const x1 = Math.min(this.imgW - 1, Math.ceil(Math.max(ax, bx) + radius + 2));
    const y1 = Math.min(this.imgH - 1, Math.ceil(Math.max(ay, by) + radius + 2));
    if (this.dirtyX1 < this.dirtyX0) {
      this.dirtyX0 = x0;
      this.dirtyY0 = y0;
      this.dirtyX1 = x1;
      this.dirtyY1 = y1;
      return;
    }
    this.dirtyX0 = Math.min(this.dirtyX0, x0);
    this.dirtyY0 = Math.min(this.dirtyY0, y0);
    this.dirtyX1 = Math.max(this.dirtyX1, x1);
    this.dirtyY1 = Math.max(this.dirtyY1, y1);
  }

  /** 撤销当前笔画时只重贴改动过的区域；整图重算在 1200 万像素上要几百毫秒，双指一落指就卡。 */
  private restoreDirty(): void {
    if (!this.hasImage) {
      return;
    }
    if (this.dirtyX1 < this.dirtyX0 || this.dirtyY1 < this.dirtyY0) {
      this.replayAll();
      return;
    }
    this.updatePreviewRegion(this.dirtyX0, this.dirtyY0, this.dirtyX1, this.dirtyY1, 0);
    this.redrawBase();
  }

  private beginStroke(): void {
    this.touches.forEach((_point: number[], id: number) => { this.strokeId = id; });
    const point = this.touches.get(this.strokeId);
    if (!point) {
      return;
    }
    this.lastStrokeX = this.toImageX(point[0]);
    this.lastStrokeY = this.toImageY(point[1]);
    this.activeRadius = this.brush;
    this.resetDirty();
    this.strokeActive = this.engine.beginStroke(this.tool, this.activeRadius,
      this.lastStrokeX, this.lastStrokeY, this.brushShape);
    if (this.strokeActive) {
      this.markDirty(this.lastStrokeX, this.lastStrokeY, this.lastStrokeX, this.lastStrokeY, this.activeRadius);
      this.updatePreviewRegion(this.lastStrokeX, this.lastStrokeY, this.lastStrokeX, this.lastStrokeY, this.activeRadius);
      this.redrawBase();
      this.drawRing(point[0], point[1]);
    }
  }

  private extendStroke(): void {
    const point = this.touches.get(this.strokeId);
    if (!point) {
      return;
    }
    const ix = this.toImageX(point[0]);
    const iy = this.toImageY(point[1]);
    if (this.engine.extendStroke(ix, iy)) {
      this.markDirty(this.lastStrokeX, this.lastStrokeY, ix, iy, this.activeRadius);
      this.updatePreviewRegion(this.lastStrokeX, this.lastStrokeY, ix, iy, this.activeRadius);
      this.redrawBase();
    }
    this.lastStrokeX = ix;
    this.lastStrokeY = iy;
    this.drawRing(point[0], point[1]);
  }

  private endStroke(): void {
    if (this.engine.commitStroke()) {
      this.opLog.push(STEP_STROKE);
      this.redoLog = [];
    }
    this.strokeActive = false;
    this.strokeId = -1;
    this.resetDirty();
    this.syncOpState();
    this.clearRing();
  }

  private cancelStroke(): void {
    const cancelled = this.engine.cancelStroke();
    this.strokeActive = false;
    this.strokeId = -1;
    this.clearRing();
    if (cancelled) {
      this.restoreDirty();
    }
    this.resetDirty();
  }

  private handlePinch(): void {
    const points: number[][] = [];
    this.touches.forEach((point: number[]) => { points.push(point); });
    if (points.length < 2) {
      return;
    }
    const dx = points[1][0] - points[0][0];
    const dy = points[1][1] - points[0][1];
    const distance = Math.sqrt(dx * dx + dy * dy);
    if (!(distance > 1)) {
      return;
    }
    const mx = (points[0][0] + points[1][0]) / 2;
    const my = (points[0][1] + points[1][1]) / 2;

    // 起手（或中途抬起一指后重新落指）只记录基准，不改变画面，避免首帧跳变
    if (!this.pinchActive || this.pinchDist <= 0) {
      this.pinchActive = true;
      this.pinchDist = distance;
      this.pinchBaseDist = distance;
      this.pinchBaseS = this.viewS;
      this.pinchMidX = mx;
      this.pinchMidY = my;
      return;
    }

    const panX = mx - this.pinchMidX;
    const panY = my - this.pinchMidY;

    // 缩放：以手势起始距离为基准（不是逐帧累乘，所以不会漂移），
    // 并且带柔性死区 —— 想平移时两指间距难免抖动，死区内的抖动不再改变缩放。
    let zoomed = false;
    if (this.pinchBaseDist > 1) {
      const k = distance / this.pinchBaseDist;
      const over = Math.abs(k - 1) - EditorPage.PINCH_DEAD_ZONE;
      let eff = 1;
      if (over > 0) {
        eff = k > 1 ? 1 + over : 1 - over;
      }
      const target = Math.max(this.fitS * 0.5, Math.min(this.fitS * 8, this.pinchBaseS * eff));
      if (Math.abs(target - this.viewS) > this.viewS * 0.0005) {
        // 以当前中点为锚缩放：中点下的图像位置保持不动
        const ax = (mx - this.viewOx) / this.viewS;
        const ay = (my - this.viewOy) / this.viewS;
        this.viewS = target;
        this.viewOx = mx - ax * target;
        this.viewOy = my - ay * target;
        zoomed = true;
      }
    }

    // 平移：中点位移一比对一跟随（缩放锚点同样是中点，两者叠加不打架）
    if (zoomed || Math.abs(panX) > 0.01 || Math.abs(panY) > 0.01) {
      this.viewOx += panX;
      this.viewOy += panY;
      this.clampView();
      this.redrawBase();
    }
    this.pinchDist = distance;
    this.pinchMidX = mx;
    this.pinchMidY = my;
  }

  private onUndo(): void {
    if (this.busy) { return; }
    this.cancelStroke();
    this.textTapPending = false;
    const step = this.opLog.pop();
    if (step === undefined) {
      return;
    }
    this.redoLog.push(step);
    if (step === STEP_TEXT) {
      const removed = this.texts.pop();
      if (removed !== undefined) {
        this.textRedo.push(removed);
        this.textCount = this.texts.length;
      }
    } else {
      this.engine.undo();
    }
    this.selTextIndex = -1;
    this.textMode = TEXT_IDLE;
    this.syncOpState();
    this.replayAll();
  }

  private onRedo(): void {
    if (this.busy) { return; }
    this.cancelStroke();
    this.textTapPending = false;
    const step = this.redoLog.pop();
    if (step === undefined) {
      return;
    }
    this.opLog.push(step);
    if (step === STEP_TEXT) {
      const back = this.textRedo.pop();
      if (back !== undefined) {
        this.texts.push(back);
        this.textCount = this.texts.length;
      }
    } else {
      this.engine.redo();
    }
    this.selTextIndex = -1;
    this.textMode = TEXT_IDLE;
    this.syncOpState();
    this.replayAll();
  }

  // 「重置」按钮已随 2026-10-27 面板精简一并移除（撤销栈还在，逐步撤销即可回到初始）；
  // 方法保留备用，将来若要做「长按撤销全部」直接调它。
  private onReset(): void {
    if (this.busy) { return; }
    this.cancelStroke();
    this.engine.reset();
    this.texts = [];
    this.textRedo = [];
    this.opLog = [];
    this.redoLog = [];
    this.textCount = 0;
    this.selTextIndex = -1;
    this.textMode = TEXT_IDLE;
    this.textDraft = '';
    this.syncOpState();
    this.replayAll();
  }

  private syncOpState(): void {
    this.canUndo = this.opLog.length > 0;
    this.canRedo = this.redoLog.length > 0;
    this.opCount = this.opLog.length;
  }

  // ================================================================
  // 文字
  // ================================================================

  /**
   * 文字工具按下画布：先只记住落点，抬起时才处理。
   * 直接 Down 就处理的话，双指缩放的第一根手指会误触发。
   * 顺便记下命中的文字 —— 单指按住它移动就是拖动位置。
   */
  private beginTextTap(): void {
    let vpX = 0;
    let vpY = 0;
    let found = false;
    this.touches.forEach((point: number[]) => {
      if (!found) {
        vpX = point[0];
        vpY = point[1];
        found = true;
      }
    });
    if (!found) {
      return;
    }
    this.textTapX = vpX;
    this.textTapY = vpY;
    this.textTapPending = true;
    const hit = this.hitTextAt(this.toImageX(vpX), this.toImageY(vpY));
    this.dragIndex = hit;
    this.dragMoved = false;
    if (hit >= 0) {
      this.dragOriginX = this.texts[hit].x;
      this.dragOriginY = this.texts[hit].y;
    }
  }

  /** 手指点选留 14vp 容差（换算成图像像素），太小根本点不中 */
  private hitTextAt(ix: number, iy: number): number {
    const pad = Math.max(6, 14 / Math.max(0.0001, this.viewS));
    return TextLayout.hitTest(this.texts, ix, iy, pad);
  }

  /** 拖动结束：清掉拖动上下文，不影响已改好的位置 */
  private endTextDrag(): void {
    this.dragIndex = -1;
    this.dragMoved = false;
  }

  /**
   * 单指移动：命中的文字跟着手指走。
   * 位移按当前缩放换算成图像像素，所以放大多少倍都「跟手」。
   */
  private dragText(): void {
    if (this.dragIndex < 0 || this.dragIndex >= this.texts.length) {
      return;
    }
    let vpX = 0;
    let vpY = 0;
    let found = false;
    this.touches.forEach((point: number[]) => {
      if (!found) {
        vpX = point[0];
        vpY = point[1];
        found = true;
      }
    });
    if (!found) {
      return;
    }
    const dxVp = vpX - this.textTapX;
    const dyVp = vpY - this.textTapY;
    // 3vp 死区：手指刚落下的抖动不该把文字挪走
    if (!this.dragMoved && Math.abs(dxVp) < 3 && Math.abs(dyVp) < 3) {
      return;
    }
    const scale = Math.max(0.0001, this.viewS);
    const item = this.texts[this.dragIndex];
    const target = TextLayout.clampCenter(this.dragOriginX + dxVp / scale, this.dragOriginY + dyVp / scale,
      TextLayout.boxW(item), TextLayout.boxH(item), this.imgW, this.imgH);
    item.x = target[0];
    item.y = target[1];
    if (!this.dragMoved) {
      this.dragMoved = true;
      // 拖动时同步选中态，面板显示的就是正在拖的这一条；但不抢键盘焦点
      this.selectTextAt(this.dragIndex, false);
    }
    this.drawTextLayer();
  }

  /**
   * 单指抬起（期间没变成双指）：拖过就是拖动（位置已改好，不再处理）；
   * 没拖则点到已有文字就选中它，点到空白处就结束当前编辑 / 在该位置新建。
   */
  private finishTextTap(): void {
    if (!this.textTapPending) {
      this.endTextDrag();
      return;
    }
    this.textTapPending = false;
    if (this.dragMoved) {
      this.endTextDrag();
      this.drawTextLayer();
      return;
    }
    this.dragIndex = -1;
    const ix = Math.max(0, Math.min(this.imgW, this.toImageX(this.textTapX)));
    const iy = Math.max(0, Math.min(this.imgH, this.toImageY(this.textTapY)));
    const hit = this.hitTextAt(ix, iy);
    if (hit >= 0) {
      this.selectTextAt(hit, false);
    } else if (this.textMode !== TEXT_IDLE) {
      // 已经在编辑（含刚点出来还没输入的空文字）：点空白 = 结束这一条，不抢着再建一条
      this.exitTextEdit();
    } else {
      this.beginNewTextAt(ix, iy);
    }
  }

  /**
   * 选中已有文字：面板切到编辑态，颜色 / 字号 / 底色都指向这一条。
   * requestKeyboard=false 时不抢焦点（点选、拖动都走这条），避免键盘挡住画布。
   */
  private selectTextAt(index: number, requestKeyboard: boolean = false): void {
    if (index < 0 || index >= this.texts.length) {
      return;
    }
    const item = this.texts[index];
    this.textMode = TEXT_EDIT;
    this.selTextIndex = index;
    this.textDraft = item.text;
    this.textSize = Math.round(item.size);
    this.textColor = item.color;
    this.textBg = item.bg;
    // 两个色轮的选中点各自跟到当前字色 / 背景色，否则用户会以为颜色对不上
    this.syncTextWheel(item.color);
    if (item.bg.length > 0) {
      const bh = TextLayout.rgbToHsv(item.bg);
      this.bgH = bh[0];
      this.bgS = bh[1];
      this.bgV = Math.max(0.05, bh[2]);
    }
    this.drawWheel();
    this.drawBgWheel();
    this.drawTextLayer();
    if (requestKeyboard) {
      this.focusTextInput();
    }
  }

  /**
   * 在指定位置新建文字：对象立刻进列表（输入即添加），还没输入时画成准星，
   * 空着离开会被自动清掉，所以不会留下看不见的空对象。
   */
  private beginNewTextAt(x: number, y: number): void {
    this.dropEmptySelected();
    const item = new TextItem('', this.textSize, this.textColor, x, y, this.textBg);
    // 点哪儿落哪儿，但不能让整块文字顶出画面
    this.clampTextItem(item);
    this.texts.push(item);
    this.textCount = this.texts.length;
    this.textRedo = [];
    this.opLog.push(STEP_TEXT);
    this.redoLog = [];
    this.syncOpState();
    this.selTextIndex = this.texts.length - 1;
    this.textMode = TEXT_EDIT;
    this.textDraft = '';
    this.drawTextLayer();
    this.focusTextInput();
  }

  private focusTextInput(): void {
    // 面板刚切态时输入框还没挂载，等一帧；失败（例如竖屏滚动区内）不影响使用
    setTimeout(() => {
      focusControl.requestFocus('textInput');
    }, 90);
  }

  /** 当前选中的是不是「刚点出来还没输入」的空文字（面板文案与自动清理都用它） */
  private selTextEmpty(): boolean {
    const i = this.selTextIndex;
    return i >= 0 && i < this.texts.length && this.texts[i].text.trim().length === 0;
  }

  /** 空文字没有存在的意义：离开它的时候直接清掉 */
  private dropEmptySelected(): void {
    const i = this.selTextIndex;
    if (this.textMode === TEXT_IDLE || i < 0 || i >= this.texts.length) {
      return;
    }
    if (this.texts[i].text.trim().length > 0) {
      return;
    }
    this.removeTextAt(i);
    this.selTextIndex = -1;
    this.textMode = TEXT_IDLE;
    this.textDraft = '';
  }

  /** 移除一条文字，并把它在撤销栈里的那一步一起摘掉（否则撤销会误删别的文字） */
  private removeTextAt(index: number): void {
    if (index < 0 || index >= this.texts.length) {
      return;
    }
    this.texts.splice(index, 1);
    const k = this.opLog.lastIndexOf(STEP_TEXT);
    if (k >= 0) {
      this.opLog.splice(k, 1);
    }
    this.redoLog = [];
    this.textRedo = [];
    this.textCount = this.texts.length;
    this.syncOpState();
  }

  /** 退出文字编辑态（切工具、点空白、删除后都要回到空闲） */
  private exitTextEdit(): void {
    // 内容被删空 / 新点出来还没输入 —— 这条已经不可见，顺手清掉
    this.dropEmptySelected();
    this.textMode = TEXT_IDLE;
    this.selTextIndex = -1;
    this.textDraft = '';
    this.drawTextLayer();
  }

  private deleteSelectedText(): void {
    const index = this.selTextIndex;
    if (index < 0 || index >= this.texts.length) {
      return;
    }
    this.removeTextAt(index);
    this.selTextIndex = -1;
    this.textMode = TEXT_IDLE;
    this.textDraft = '';
    this.drawTextLayer();
  }

  /**
   * 把文字中心夹回图内。整块文字放得下时保证四边不出界；只有文字本身就比图宽
   * （超长文本 / 超大字）时才允许越界、由导出裁掉两侧。
   *
   * 新人常踩的坑：新建落点、输入变长、调大字号这三处如果不重新限位，
   * 屏幕上看着还在画面里（旧版还有字号偏小的干扰），导出就少一截。
   */
  private clampTextItem(item: TextItem): void {
    const c = TextLayout.clampCenter(item.x, item.y,
      TextLayout.boxW(item), TextLayout.boxH(item), this.imgW, this.imgH);
    item.x = c[0];
    item.y = c[1];
  }

  /** 内容变化：直接写回选中的那条（新建的文字已经是列表里的真对象），所以是「输入即添加」 */
  private onTextDraftChange(value: string): void {
    this.textDraft = value;
    if (this.textMode === TEXT_EDIT && this.selTextIndex >= 0 &&
      this.selTextIndex < this.texts.length) {
      const item = this.texts[this.selTextIndex];
      item.text = value;
      // 文字变长了要重新限位，否则末尾会顶出画面右边界
      this.clampTextItem(item);
    }
    this.drawTextLayer();
  }

  /** 字号 / 颜色 / 底色变化：编辑态直接写回选中项并重绘 */
  private applyTextStyle(): void {
    if (this.textMode === TEXT_EDIT && this.selTextIndex >= 0 &&
      this.selTextIndex < this.texts.length) {
      const item = this.texts[this.selTextIndex];
      item.size = this.textSize;
      item.color = this.textColor;
      item.bg = this.textBg;
      // 字号变了盒子就变了，同样要重新限位
      this.clampTextItem(item);
    }
    this.drawTextLayer();
  }

  /**
   * 新建文字的默认字号（图像像素）：300 封顶，不跟着图像尺寸放大 —— 手机上默认就该是一眼看清的大字。
   * 但小图（如 1440×960 的截图）用满 300 会让 6 个字比图还宽，既摆不到边上又盖满画面，
   * 所以再按「一行排 6 个全角字、约占图宽 90%」收一次；大图（宽 >= 2000）仍原样取 300。
   */
  private defaultTextSize(): number {
    return TextLayout.defaultSize(this.imgW, this.imgH, EditorPage.TEXT_SIZE_DEFAULT,
      EditorPage.TEXT_SIZE_MIN, EditorPage.TEXT_FIT_CHARS);
  }

  /** 切换工具：切到文字时按图像尺寸给一次默认字号，之后不再覆盖用户设置 */
  private selectTool(tool: number): void {
    if (this.tool === tool) {
      return;
    }
    this.tool = tool;
    this.clearRing();
    if (tool !== CutoutTool.TEXT && this.textMode !== TEXT_IDLE) {
      // 切走文字工具就放弃选中，否则虚线框会一直挂在那儿
      this.exitTextEdit();
    }
    if (tool === CutoutTool.TEXT) {
      if (!this.textSizeInit && this.imgW > 0 && this.imgH > 0) {
        this.textSizeInit = true;
        this.textSize = Math.min(EditorPage.TEXT_SIZE_MAX, this.defaultTextSize());
      }
      // 两个色轮都是新挂载的 Canvas，等一帧再画，避免 ctx.width 还是 0
      setTimeout(() => {
        this.drawWheel();
        this.drawBgWheel();
      }, 60);
    }
  }

  /** HSV -> #RRGGBB */
  private static hsvToHex(h: number, s: number, v: number): string {
    const hue = ((h % 360) + 360) % 360 / 60;
    const sector = Math.floor(hue);
    const f = hue - sector;
    const p = v * (1 - s);
    const q = v * (1 - s * f);
    const t = v * (1 - s * (1 - f));
    let r = 0;
    let g = 0;
    let b = 0;
    if (sector === 0) {
      r = v; g = t; b = p;
    } else if (sector === 1) {
      r = q; g = v; b = p;
    } else if (sector === 2) {
      r = p; g = v; b = t;
    } else if (sector === 3) {
      r = p; g = q; b = v;
    } else if (sector === 4) {
      r = t; g = p; b = v;
    } else {
      r = v; g = p; b = q;
    }
    const hex = (n: number): string => {
      const k = Math.max(0, Math.min(255, Math.round(n * 255)));
      return k < 16 ? '0' + k.toString(16) : k.toString(16);
    };
    return '#' + hex(r) + hex(g) + hex(b);
  }

  /**
   * 色轮取色：字色轮与背景色轮共用同一套几何，isBg 决定写到哪一组的 HSV 上。
   */
  /**
   * 色轮 / 明度条按住期间锁住外层参数列表的滚动。
   * 抬手后延后一点再放开：手指离开那一帧系统还会补发移动事件，
   * 立刻解锁会让列表「接力」滑一下。
   */
  private holdPanelScroll(hold: boolean): void {
    if (this.wheelUnlockTimer >= 0) {
      clearTimeout(this.wheelUnlockTimer);
      this.wheelUnlockTimer = -1;
    }
    if (hold) {
      this.wheelDrag = true;
      return;
    }
    this.wheelUnlockTimer = setTimeout(() => {
      this.wheelUnlockTimer = -1;
      this.wheelDrag = false;
    }, 90);
  }

  private pickWheelColor(vpX: number, vpY: number,
    ctx: CanvasRenderingContext2D, isBg: boolean): void {
    const size = ctx.width;
    if (size <= 0) {
      return;
    }
    const cx = size / 2;
    const cy = size / 2;
    const r = size / 2 - 2;
    const dx = vpX - cx;
    const dy = vpY - cy;
    const dist = Math.sqrt(dx * dx + dy * dy);
    // 色轮从正上方（12 点）开始顺时针排 H
    const h = (Math.atan2(dy, dx) * 180 / Math.PI + 90 + 360) % 360;
    const s = Math.min(1, dist / Math.max(1, r));
    if (isBg) {
      this.bgH = h;
      this.bgS = s;
      this.applyBgColor(EditorPage.hsvToHex(h, s, this.bgV));
      return;
    }
    this.wheelH = h;
    this.wheelS = s;
    this.textColor = EditorPage.hsvToHex(h, s, this.wheelV);
    this.drawWheel();
    this.applyTextStyle();
  }

  private setWheelValue(value: number): void {
    this.wheelV = Math.max(0.05, Math.min(1, value));
    this.textColor = EditorPage.hsvToHex(this.wheelH, this.wheelS, this.wheelV);
    this.drawWheel();
    this.applyTextStyle();
  }

  private setPreset(color: string): void {
    this.textColor = color;
    // 预设色同样把色轮选中点挪过去，否则看起来「选了色但轮上没动」
    this.syncTextWheel(color);
    this.drawWheel();
    this.applyTextStyle();
  }

  /** 把字色轮的选中点挪到指定颜色 */
  private syncTextWheel(color: string): void {
    const hsv = TextLayout.rgbToHsv(color);
    this.wheelH = hsv[0];
    this.wheelS = hsv[1];
    this.wheelV = Math.max(0.05, hsv[2]);
  }

  /** 背景色轮：明度变化 → 背景色跟着变 */
  private setBgWheelValue(value: number): void {
    this.bgV = Math.max(0.05, Math.min(1, value));
    this.applyBgColor(EditorPage.hsvToHex(this.bgH, this.bgS, this.bgV));
  }

  /**
   * 文字背景色（'' = 无背景），实时写回选中文字，同时把背景色轮的选中点同步过去。
   * 底色和字色太接近时自动把字色换成对比色 —— 否则白底白字等于把字弄没了。
   */
  private applyBgColor(color: string): void {
    this.textBg = color;
    if (color.length > 0) {
      const hsv = TextLayout.rgbToHsv(color);
      this.bgH = hsv[0];
      this.bgS = hsv[1];
      this.bgV = Math.max(0.05, hsv[2]);
      this.drawBgWheel();
      const flip = TextLayout.contrastOn(color, this.textColor);
      if (flip.length > 0) {
        this.textColor = flip;
        this.syncTextWheel(flip);
        this.drawWheel();
      }
    }
    this.applyTextStyle();
  }

  /** 文字背景当前值的文字说明（面板右侧读出来，免得「色块到底点了没」靠猜） */
  private bgLabel(): Resource {
    if (this.textBg.length === 0) {
      return $r('app.string.label_bg_none');
    }
    if (this.textBg === '#FFFFFF') {
      return $r('app.string.label_bg_white');
    }
    if (this.textBg === '#000000') {
      return $r('app.string.label_bg_black');
    }
    return $r('app.string.label_bg_custom');
  }

  /** 字号变化：编辑态直接改选中文字并重绘 */
  private setTextSize(value: number): void {
    this.textSize = value;
    this.applyTextStyle();
  }

  /** 色轮绘制：H 用 120 段扇形，S 用中心白→边缘透明的径向渐变，V 用整轮压暗；再画选中点 */
  private drawWheelOn(ctx: CanvasRenderingContext2D, h: number, s: number, v: number): void {
    const size = ctx.width;
    if (size <= 0) {
      return;
    }
    const cx = size / 2;
    const cy = size / 2;
    const r = size / 2 - 2;
    ctx.clearRect(0, 0, size, size);
    const steps = 120;
    for (let i = 0; i < steps; i++) {
      const a0 = i / steps * Math.PI * 2 - Math.PI / 2;
      const a1 = (i + 1) / steps * Math.PI * 2 - Math.PI / 2;
      ctx.beginPath();
      ctx.moveTo(cx, cy);
      ctx.arc(cx, cy, r, a0, a1);
      ctx.closePath();
      ctx.fillStyle = EditorPage.hsvToHex(i / steps * 360, 1, 1);
      ctx.fill();
    }
    const white = ctx.createRadialGradient(cx, cy, 0, cx, cy, r);
    white.addColorStop(0, 'rgba(255,255,255,1)');
    white.addColorStop(1, 'rgba(255,255,255,0)');
    ctx.beginPath();
    ctx.arc(cx, cy, r, 0, Math.PI * 2);
    ctx.fillStyle = white;
    ctx.fill();
    if (v < 1) {
      ctx.beginPath();
      ctx.arc(cx, cy, r, 0, Math.PI * 2);
      ctx.fillStyle = 'rgba(0,0,0,' + (1 - v).toFixed(3) + ')';
      ctx.fill();
    }
    // 选中点
    const angle = (h - 90) * Math.PI / 180;
    const px = cx + Math.cos(angle) * s * r;
    const py = cy + Math.sin(angle) * s * r;
    ctx.beginPath();
    ctx.arc(px, py, 7, 0, Math.PI * 2);
    ctx.strokeStyle = v > 0.5 ? 'rgba(0,0,0,0.75)' : 'rgba(255,255,255,0.9)';
    ctx.lineWidth = 2;
    ctx.stroke();
    ctx.beginPath();
    ctx.arc(px, py, 5.5, 0, Math.PI * 2);
    ctx.strokeStyle = 'rgba(255,255,255,0.9)';
    ctx.lineWidth = 1.5;
    ctx.stroke();
  }

  /** 字色轮 */
  private drawWheel(): void {
    this.drawWheelOn(this.colorCtx, this.wheelH, this.wheelS, this.wheelV);
  }

  /** 背景色轮（与字色轮完全独立的一套 HSV） */
  private drawBgWheel(): void {
    this.drawWheelOn(this.bgColorCtx, this.bgH, this.bgS, this.bgV);
  }

  /** 一段文字所需的光栅画布尺寸（全整数）：每字 1em + 左右各 1em 余量，高 2em */
  private static textCanvasSize(item: TextItem): number[] {
    const fontSize = Math.max(1, Math.round(item.size));
    const cw = Math.max(8, Math.ceil(fontSize * (item.text.length + 2)));
    const ch = Math.max(8, Math.ceil(fontSize * 2));
    return [cw, ch];
  }

  /**
   * 把一段文字光栅化成小像素块（图像分辨率，物理像素 1:1）。
   *
   * 画布尺寸**只按字数给足**：每字 1em（等于最常见的全角字宽，也大于拉丁字母最宽的 W ≈ 0.94em），
   * 再各留 1em 余量，文字居中画进去；不拿 `measureText` 的前进宽度当画布尺寸的依据 ——
   * 前进宽度不含字形外延，字体回退后实际墨迹还可能更宽，按它定尺寸就会把字右边切掉（「显示不全」）。
   * 画完扫 alpha 求真实墨迹外接框，按它裁 patch，裁切偏移算进 patch 左上角，
   * 所以画布给大了只是留白，最终尺寸完全由墨迹决定。
   *
   * 尺寸必须全整数：小数尺寸开离屏画布、`getImageData` 会返回另一套尺寸，
   * flattenTexts 的长度校验必然不过，症状是导出图里文字整段消失。
   *
   * 内存：ctx 来自 flattenTexts 的**共享画布**（按全部文字的最大需求只开一块），
   * 每段先整幅清屏再画，不再逐段 new OffscreenCanvas（多画布并存是导出内存峰值的主因）。
   */
  private renderTextPatch(item: TextItem, ctx: OffscreenCanvasRenderingContext2D): TextPatch | undefined {
    const text = item.text;
    if (text.length === 0 || item.size <= 0) {
      return undefined;
    }
    const fontSize = Math.max(1, Math.round(item.size));
    const pad = Math.max(2, Math.round(TextLayout.padOf(fontSize)));
    const fontSpec = fontSize + 'px sans-serif';
    const size = EditorPage.textCanvasSize(item);
    const cw = size[0];
    const ch = size[1];
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.font = fontSpec;
    // measureText 只剩一处用途：底色块宽度要和屏幕同口径（屏幕按前进宽度 + 2*pad 画）
    const measured = ctx.measureText(text).width;
    if (item.bg.length > 0) {
      // 底色块口径与屏幕一致：宽 = 文本宽 + 2*pad，高 = 行高
      const bgW = Math.min(cw, Math.max(1, Math.ceil(measured) + pad * 2));
      const bgH = Math.min(ch, Math.max(1, Math.ceil(fontSize * TextLayout.LINE_HEIGHT)));
      ctx.fillStyle = item.bg;
      ctx.fillRect(Math.round((cw - bgW) / 2), Math.round((ch - bgH) / 2), bgW, bgH);
    }
    ctx.fillStyle = item.color;
    ctx.fillText(text, cw / 2, ch / 2);
    const img = ctx.getImageData(0, 0, cw, ch);
    const data = TextRaster.align(img.data, img.width, img.height, cw, ch);
    if (data === undefined) {
      console.error('[Editor] text patch unusable len=' + img.data.length +
        ' reported=' + img.width + 'x' + img.height + ' want=' + cw + 'x' + ch);
      return undefined;
    }
    // 按真实墨迹裁（底色块也算内容），四周外扩 1px 收抗锯齿
    const box = TextRaster.contentBox(data, cw, ch, 8);
    if (box === undefined) {
      console.error('[Editor] text patch empty text=' + text + ' size=' + fontSize);
      return undefined;
    }
    const x0 = Math.max(0, box[0] - 1);
    const y0 = Math.max(0, box[1] - 1);
    const x1 = Math.min(cw - 1, box[2] + 1);
    const y1 = Math.min(ch - 1, box[3] + 1);
    const w = x1 - x0 + 1;
    const h = y1 - y0 + 1;
    const out = new Uint8Array(w * h * 4);
    for (let y = 0; y < h; y++) {
      const from = ((y + y0) * cw + x0) * 4;
      out.set(data.subarray(from, from + w * 4), y * w * 4);
    }
    return new TextPatch(Math.round(item.x - cw / 2 + x0), Math.round(item.y - ch / 2 + y0), w, h, out);
  }

  /** 把文字按 source-over 叠进导出用的 RGBA（文字不受抠图掩码裁剪） */
  private flattenTexts(rgba: Uint8Array): void {
    // 共享画布只开一块，尺寸 = 全部文字里的最大需求；逐段渲染→裁切→合成，上一段的引用随即失效
    let maxW = 0;
    let maxH = 0;
    for (let i = 0; i < this.texts.length; i++) {
      const item = this.texts[i];
      if (item.text.length === 0 || item.size <= 0) {
        continue;
      }
      const size = EditorPage.textCanvasSize(item);
      maxW = Math.max(maxW, size[0]);
      maxH = Math.max(maxH, size[1]);
    }
    if (maxW === 0 || maxH === 0) {
      return;
    }
    const off = new OffscreenCanvas(maxW, maxH, LengthMetricsUnit.PX);
    const ctx = off.getContext('2d', new RenderingContextSettings(true));
    for (let i = 0; i < this.texts.length; i++) {
      // 共享画布可能比本段大、还留着上一段的内容，整幅清掉（PX 画布单位即像素）
      ctx.clearRect(0, 0, maxW, maxH);
      const patch = this.renderTextPatch(this.texts[i], ctx);
      if (patch === undefined) {
        continue;
      }
      // 数据与声明尺寸必须严格对齐，否则每行跨度错位会把文字画成横条纹
      if (patch.data.length !== patch.w * patch.h * 4 || patch.w <= 0 || patch.h <= 0) {
        console.error('[Editor] bad text patch ' + patch.w + 'x' + patch.h + ' len=' + patch.data.length);
        continue;
      }
      for (let y = 0; y < patch.h; y++) {
        const dy = patch.y + y;
        if (dy < 0 || dy >= this.imgH) {
          continue;
        }
        for (let x = 0; x < patch.w; x++) {
          const dx = patch.x + x;
          if (dx < 0 || dx >= this.imgW) {
            continue;
          }
          const si = (y * patch.w + x) * 4;
          const ta = patch.data[si + 3] / 255;
          if (ta <= 0) {
            continue;
          }
          const di = (dy * this.imgW + dx) * 4;
          const da = rgba[di + 3] / 255;
          const outA = ta + da * (1 - ta);
          if (outA <= 0) {
            continue;
          }
          for (let c = 0; c < 3; c++) {
            const tc = patch.data[si + c];
            const dc = rgba[di + c];
            rgba[di + c] = Math.round((tc * ta + dc * da * (1 - ta)) / outA);
          }
          rgba[di + 3] = Math.round(outA * 255);
        }
      }
    }
  }

  private static escapeXml(s: string): string {
    return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  /** SVG 里文字用原生 <text>，矢量导出同样清晰（不参与矢量轮廓，但跟着走） */
  private svgTextElements(): string {
    let out = '';
    for (let i = 0; i < this.texts.length; i++) {
      const it = this.texts[i];
      // 还没输入的空文字（刚点出来的）不导出，免得留下空 <text> 节点
      if (it.text.length === 0) {
        continue;
      }
      if (it.bg.length > 0) {
        // 底色用矩形（在 text 之前输出，保证叠在文字下面）
        const bw = TextLayout.boxW(it);
        const bh = TextLayout.boxH(it);
        out += '<rect x="' + (it.x - bw / 2).toFixed(1) + '" y="' + (it.y - bh / 2).toFixed(1) +
          '" width="' + bw.toFixed(1) + '" height="' + bh.toFixed(1) +
          '" rx="' + Math.min(12, bh * 0.22).toFixed(1) + '" fill="' + it.bg + '"/>';
      }
      out += '<text x="' + it.x.toFixed(1) + '" y="' + it.y.toFixed(1) +
        '" font-family="sans-serif" font-size="' + it.size.toFixed(1) +
        '" fill="' + it.color + '" text-anchor="middle" dominant-baseline="central">' +
        EditorPage.escapeXml(it.text) + '</text>';
    }
    return out;
  }

  // ================================================================
  // 导出
  // ================================================================
  /** 前景 RGB（取自原图）+ 当前 alpha 合成 RGBA 字节 */
  private compositeRGBA(alpha: Uint8Array): Uint8Array {
    const src = this.sourceRGBA;
    const out = new Uint8Array(this.imgW * this.imgH * 4);
    for (let i = 0; i < alpha.length; i++) {
      const j = i * 4;
      out[j] = src[j];
      out[j + 1] = src[j + 1];
      out[j + 2] = src[j + 2];
      out[j + 3] = alpha[i];
    }
    return out;
  }

  private async buildPng(alpha: Uint8Array): Promise<ArrayBuffer> {
    const rgba = this.compositeRGBA(alpha);
    // 文字叠在抠图结果之上；光栅化失败只丢文字，不能连累整张图导出
    try {
      this.flattenTexts(rgba);
    } catch (err) {
      console.error('[Editor] text flatten failed: ' + JSON.stringify(err));
    }
    const pm = await SegUtil.pixelMapFromRGBA(rgba, this.imgW, this.imgH);
    try {
      return await SegUtil.packPng(pm);
    } finally {
      pm.release();
    }
  }

  private async buildSvg(alpha: Uint8Array, srcRGBA: Uint8Array): Promise<string> {
    const threshold = 128;
    let d = Vectorizer.buildPathData(alpha, this.imgW, this.imgH, threshold, this.simplify, true);
    if (d.length === 0) {
      // 全不透明等极端情况没有轮廓，退化为整幅矩形路径
      d = 'M0 0H' + this.imgW + 'V' + this.imgH + 'H0Z';
    }
    const xmlHead = '<?xml version="1.0" encoding="UTF-8"?>\n';
    const svgOpen = '<svg xmlns="http://www.w3.org/2000/svg" ' +
      'xmlns:xlink="http://www.w3.org/1999/xlink" version="1.1" ';
    if (this.svgMode === SvgMode.SOLID) {
      const fill = Vectorizer.averageColor(srcRGBA, alpha, this.imgW, this.imgH);
      const solid = xmlHead + svgOpen + 'width="' + this.imgW + '" height="' + this.imgH +
        '" viewBox="0 0 ' + this.imgW + ' ' + this.imgH + '">' +
        '<path fill="' + fill + '" fill-rule="evenodd" d="' + d + '"/>' +
        this.svgTextElements() + '</svg>';
      console.info('[svg] solid len=' + solid.length + ' dLen=' + d.length + ' fill=' + fill);
      return solid;
    }
    // 轮廓 + 嵌入抠好的 PNG（裁到主体外接框，控制体积）
    let minX = this.imgW;
    let minY = this.imgH;
    let maxX = -1;
    let maxY = -1;
    for (let i = 0; i < alpha.length; i++) {
      if (alpha[i] > threshold) {
        const x = i % this.imgW;
        const y = (i - x) / this.imgW;
        if (x < minX) {
          minX = x;
        }
        if (x > maxX) {
          maxX = x;
        }
        if (y < minY) {
          minY = y;
        }
        if (y > maxY) {
          maxY = y;
        }
      }
    }
    if (maxX < 0) {
      return xmlHead + svgOpen + 'width="1" height="1" viewBox="0 0 1 1"></svg>';
    }
    const pad = 2;
    minX = Math.max(0, minX - pad);
    minY = Math.max(0, minY - pad);
    maxX = Math.min(this.imgW - 1, maxX + pad);
    maxY = Math.min(this.imgH - 1, maxY + pad);
    const bw = maxX - minX + 1;
    const bh = maxY - minY + 1;
    const cropped = new Uint8Array(bw * bh * 4);
    for (let y = 0; y < bh; y++) {
      const srcRow = (minY + y) * this.imgW + minX;
      const dstRow = y * bw;
      for (let x = 0; x < bw; x++) {
        const si = (srcRow + x) * 4;
        const di = (dstRow + x) * 4;
        cropped[di] = srcRGBA[si];
        cropped[di + 1] = srcRGBA[si + 1];
        cropped[di + 2] = srcRGBA[si + 2];
        cropped[di + 3] = alpha[srcRow + x];
      }
    }
    // 内嵌位图先降采样：12MP 照片裁出来仍有几 MB，base64 再放大 1.33 倍，
    // 大体积 SVG 在不少看图器里会被直接放弃（表现就是「空白图片」）
    const embed = EditorPage.resizeRGBA(cropped, bw, bh, SVG_EMBED_MAX);
    const pm = await SegUtil.pixelMapFromRGBA(embed.data, embed.w, embed.h);
    let pngBuf: ArrayBuffer;
    try {
      pngBuf = await SegUtil.packPng(pm);
    } finally {
      pm.release();
    }
    const b64 = FileUtil.toBase64(new Uint8Array(pngBuf));
    // viewBox 要连文字一起兜住：文字可以拖到主体外接框外面，只按主体裁会把字切掉。
    // 位图仍按主体外接框摆放，viewBox 用「主体 ∪ 全部文字」的并集。
    let vMinX = minX;
    let vMinY = minY;
    let vMaxX = maxX;
    let vMaxY = maxY;
    for (let i = 0; i < this.texts.length; i++) {
      const it = this.texts[i];
      if (it.text.length === 0) {
        continue;
      }
      const hw = TextLayout.boxW(it) / 2 + 2;
      const hh = TextLayout.boxH(it) / 2 + 2;
      vMinX = Math.min(vMinX, Math.floor(it.x - hw));
      vMinY = Math.min(vMinY, Math.floor(it.y - hh));
      vMaxX = Math.max(vMaxX, Math.ceil(it.x + hw));
      vMaxY = Math.max(vMaxY, Math.ceil(it.y + hh));
    }
    const vw = vMaxX - vMinX + 1;
    const vh = vMaxY - vMinY + 1;
    // 全图统一用「原图像素坐标系」：viewBox 直接取上面的并集，位图也按原坐标摆放，
    // 不再需要 transform 嵌套 —— 少一层变换，就对查看器的兼容性更好一层。
    //
    // 只用两层：① 纯色剪影路径（矢量轮廓，任何查看器都能画）+ ② 带 alpha 通道的位图盖在上面。
    // 特意**不用** clipPath 去裁位图：位图自己就有透明通道，裁不裁视觉一致；而 clipPath 一旦被
    // 某个查看器解析失败，整幅内容会被裁没 —— 那正是「导出 SVG 是空白图片」的成因。
    // 剪影留作兜底：不认 data URI 内嵌位图的查看器（图库/文件管理预览很常见）至少能看见主体形状。
    const fallback = Vectorizer.averageColor(srcRGBA, alpha, this.imgW, this.imgH);
    const svg = xmlHead + svgOpen + 'width="' + vw + '" height="' + vh +
      '" viewBox="' + vMinX + ' ' + vMinY + ' ' + vw + ' ' + vh + '">' +
      '<path fill="' + fallback + '" fill-rule="evenodd" d="' + d + '"/>' +
      '<image x="' + minX + '" y="' + minY + '" width="' + bw + '" height="' + bh +
      '" preserveAspectRatio="none" ' +
      'xlink:href="data:image/png;base64,' + b64 + '"/>' +
      this.svgTextElements() +
      '</svg>';
    console.info('[svg] embed len=' + svg.length + ' b64=' + b64.length +
      ' box=' + bw + 'x' + bh + ' view=' + vw + 'x' + vh + ' embed=' + embed.w + 'x' + embed.h +
      ' dLen=' + d.length);
    return svg;
  }

  /**
   * 盒式降采样。RGB 按 alpha 加权平均（否则边缘会把透明像素的黑色混进来，抠图边缘发灰黑）。
   * 已经足够小的直接原样返回，不做无谓的像素搬运。
   */
  private static resizeRGBA(src: Uint8Array, w: number, h: number, maxSide: number): RGBAImage {
    const longest = Math.max(w, h);
    if (longest <= maxSide) {
      return new RGBAImage(src, w, h);
    }
    const tw = Math.max(1, Math.round(w * maxSide / longest));
    const th = Math.max(1, Math.round(h * maxSide / longest));
    const out = new Uint8Array(tw * th * 4);
    for (let y = 0; y < th; y++) {
      const y0 = Math.floor(y * h / th);
      let y1 = Math.floor((y + 1) * h / th);
      if (y1 <= y0) {
        y1 = y0 + 1;
      }
      for (let x = 0; x < tw; x++) {
        const x0 = Math.floor(x * w / tw);
        let x1 = Math.floor((x + 1) * w / tw);
        if (x1 <= x0) {
          x1 = x0 + 1;
        }
        let sa = 0;
        let sr = 0;
        let sg = 0;
        let sb = 0;
        let n = 0;
        for (let sy = y0; sy < y1 && sy < h; sy++) {
          const row = sy * w;
          for (let sx = x0; sx < x1 && sx < w; sx++) {
            const i = (row + sx) * 4;
            const a = src[i + 3];
            sa += a;
            sr += src[i] * a;
            sg += src[i + 1] * a;
            sb += src[i + 2] * a;
            n++;
          }
        }
        const o = (y * tw + x) * 4;
        out[o + 3] = n > 0 ? Math.round(sa / n) : 0;
        if (sa > 0) {
          out[o] = Math.round(sr / sa);
          out[o + 1] = Math.round(sg / sa);
          out[o + 2] = Math.round(sb / sa);
        }
      }
    }
    return new RGBAImage(out, tw, th);
  }

  private static stamp(): string {
    const d = new Date();
    const p = (n: number): string => (n < 10 ? '0' + n : '' + n);
    return '' + d.getFullYear() + p(d.getMonth() + 1) + p(d.getDate()) +
      '_' + p(d.getHours()) + p(d.getMinutes()) + p(d.getSeconds());
  }

  private async doExport(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.cancelStroke();
    const alpha = this.engine.currentAlpha();
    let opaque = 0;
    for (let i = 0; i < alpha.length; i++) {
      if (alpha[i] > (this.exportFormat === ExportFormat.PNG ? 0 : 128)) {
        opaque++;
      }
    }
    if (opaque === 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_no_content'), duration: 2500 });
      return;
    }
    this.busy = true;
    this.busyText = $r('app.string.loading_export');
    let outcome: SaveOutcome = SaveOutcome.FAILED;
    try {
      const name = FILE_NAME_PREFIX + EditorPage.stamp();
      if (this.exportFormat === ExportFormat.PNG) {
        const buf = await this.buildPng(alpha);
        if (this.disposed) { return; }
        outcome = await FileUtil.saveData(name + '.png', buf);
      } else {
        const srcRGBA = this.sourceRGBA;
        const svg = await this.buildSvg(alpha, srcRGBA);
        if (this.disposed) { return; }
        outcome = await FileUtil.saveData(name + '.svg', FileUtil.stringToBytes(svg));
      }
    } catch (err) {
      console.error('[Editor] doExport failed: ' + JSON.stringify(err));
      outcome = SaveOutcome.FAILED;
    } finally {
      if (!this.disposed) { this.busy = false; }
    }
    if (this.disposed || outcome === SaveOutcome.CANCELLED) { return; }
    // SVG 的渲染能力取决于查看器（图库/文件管理的预览器常不支持内嵌位图），提示一下省得以为文件坏了
    const doneTip: Resource = this.exportFormat === ExportFormat.SVG
      ? $r('app.string.toast_export_svg_done')
      : $r('app.string.toast_export_done');
    this.getUIContext().getPromptAction().showToast({
      message: outcome === SaveOutcome.SAVED ? doneTip : $r('app.string.toast_export_failed'),
      duration: 2500
    });
    if (outcome === SaveOutcome.SAVED) {
      this.showExport = false;
    }
  }

  /**
   * PNG 直存系统图库：由 SaveButton 安全部件授权，无需选择位置，
   * 图库会自动按应用名归档相册（首次保存时自动创建）。
   */
  private async doExportToGallery(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    this.cancelStroke();
    const alpha = this.engine.currentAlpha();
    let opaque = 0;
    for (let i = 0; i < alpha.length; i++) {
      if (alpha[i] > 0) {
        opaque++;
      }
    }
    if (opaque === 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_no_content'), duration: 2500 });
      return;
    }
    const context = this.getUIContext().getHostContext();
    if (!context) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.toast_export_failed'), duration: 2000 });
      return;
    }
    this.busy = true;
    this.busyText = $r('app.string.loading_export');
    let outcome: SaveOutcome = SaveOutcome.FAILED;
    try {
      const buf = await this.buildPng(alpha);
      if (this.disposed) { return; }
      outcome = await FileUtil.saveToGallery(context,
        FILE_NAME_PREFIX + EditorPage.stamp(), 'png', buf);
    } catch (err) {
      console.error('[Editor] doExportToGallery failed: ' + JSON.stringify(err));
      outcome = SaveOutcome.FAILED;
    } finally {
      if (!this.disposed) { this.busy = false; }
    }
    if (this.disposed) { return; }
    this.getUIContext().getPromptAction().showToast({
      message: outcome === SaveOutcome.SAVED ? $r('app.string.toast_saved_to_gallery') : $r('app.string.toast_export_failed'),
      duration: 2000
    });
    if (outcome === SaveOutcome.SAVED) {
      this.showExport = false;
    }
  }

  // ================================================================
  // 作品保存 / 继续编辑
  // ================================================================
  /**
   * 保存到应用内「图库」：原图 + 当前掩码 + 文字 + 缩略图写进应用沙箱，
   * 之后可从首页图库重新打开继续编辑。已保存过的作品会覆盖同一个 id。
   */
  private async saveToLibrary(): Promise<void> {
    if (!this.hasImage || this.busy) {
      return;
    }
    const context = this.getUIContext().getHostContext();
    if (!context) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_project_save_failed'), duration: 2000
      });
      return;
    }
    this.cancelStroke();
    this.busy = true;
    this.busyText = $r('app.string.loading_save');
    let ok = false;
    try {
      const alpha = this.engine.currentAlpha();
      const original = this.origPm;
      if (!original) {
        throw new Error('no source image');
      }
      const now = Date.now();
      const id = this.projectId.length > 0 ? this.projectId : 'p' + now;
      const sourcePng = await SegUtil.packPng(original);
      if (this.disposed) {
        return;
      }
      // 掩码只占 alpha 通道，RGB 留 0；解码后取每像素第 4 字节即可还原
      const maskRGBA = new Uint8Array(this.imgW * this.imgH * 4);
      for (let i = 0; i < alpha.length; i++) {
        maskRGBA[i * 4 + 3] = alpha[i];
      }
      const maskPm = await SegUtil.pixelMapFromRGBA(maskRGBA, this.imgW, this.imgH);
      let maskPng: ArrayBuffer;
      try {
        maskPng = await SegUtil.packPng(maskPm);
      } finally {
        maskPm.release();
      }
      if (this.disposed) {
        return;
      }
      const composed = this.compositeRGBA(alpha);
      try {
        this.flattenTexts(composed);
      } catch (err) {
        console.error('[Editor] thumb text flatten failed: ' + JSON.stringify(err));
      }
      const thumb = EditorPage.resizeRGBA(composed, this.imgW, this.imgH, 512);
      const thumbPm = await SegUtil.pixelMapFromRGBA(thumb.data, thumb.w, thumb.h);
      let thumbPng: ArrayBuffer;
      try {
        thumbPng = await SegUtil.packPng(thumbPm);
      } finally {
        thumbPm.release();
      }
      if (this.disposed) {
        return;
      }
      const meta = new ProjectMeta();
      meta.id = id;
      meta.name = ProjectStore.formatName(now);
      meta.savedAt = now;
      meta.width = this.imgW;
      meta.height = this.imgH;
      meta.texts = [];
      for (let i = 0; i < this.texts.length; i++) {
        if (this.texts[i].text.length > 0) {
          meta.texts.push(ProjectStore.fromTextItem(this.texts[i]));
        }
      }
      ok = ProjectStore.saveProject(context.filesDir, meta, sourcePng, maskPng, thumbPng);
      if (ok) {
        this.projectId = id;
      }
    } catch (err) {
      console.error('[Editor] save project failed: ' + JSON.stringify(err));
      ok = false;
    } finally {
      if (!this.disposed) {
        this.busy = false;
      }
    }
    if (this.disposed) {
      return;
    }
    this.getUIContext().getPromptAction().showToast({
      message: ok ? $r('app.string.toast_project_saved') : $r('app.string.toast_project_save_failed'),
      duration: 2000
    });
  }

  /** 从图库打开作品：读 meta + 原图 + 掩码，恢复成可继续编辑的文档 */
  private async openProject(id: string): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_project_open_failed'), duration: 2000
      });
      this.getUIContext().getRouter().back();
      return;
    }
    const meta = ProjectStore.readMeta(context.filesDir, id);
    if (!meta || meta.width <= 0 || meta.height <= 0) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_project_open_failed'), duration: 2000
      });
      this.getUIContext().getRouter().back();
      return;
    }
    this.busy = true;
    this.busyText = $r('app.string.loading_open_project');
    let sourcePm: image.PixelMap | undefined = undefined;
    let maskPm: image.PixelMap | undefined = undefined;
    let ok = false;
    try {
      sourcePm = await ProjectStore.decodeImage(ProjectStore.sourcePath(context.filesDir, id));
      maskPm = await ProjectStore.decodeImage(ProjectStore.maskPath(context.filesDir, id));
      if (!sourcePm || !maskPm || this.disposed) {
        throw new Error('project image missing');
      }
      const alpha = SegUtil.extractAlpha(SegUtil.readRGBA(maskPm), meta.width, meta.height);
      this.origPm = sourcePm;
      sourcePm = undefined;
      this.projectId = id;
      this.prepareDocument(alpha);
      const restored: TextItem[] = [];
      for (let i = 0; i < meta.texts.length; i++) {
        restored.push(ProjectStore.toTextItem(meta.texts[i]));
      }
      this.texts = restored;
      this.textCount = restored.length;
      this.syncOpState();
      this.fitView();
      this.replayAll();
      ok = true;
    } catch (err) {
      console.error('[Editor] open project failed: ' + JSON.stringify(err));
    } finally {
      if (sourcePm) {
        this.releasePixelMap(sourcePm);
      }
      if (maskPm) {
        this.releasePixelMap(maskPm);
      }
      if (!this.disposed) {
        this.busy = false;
      }
    }
    if (this.disposed) {
      return;
    }
    if (!ok) {
      this.getUIContext().getPromptAction().showToast({
        message: $r('app.string.toast_project_open_failed'), duration: 2000
      });
      this.getUIContext().getRouter().back();
    }
  }

  // ================================================================
  // UI
  // ================================================================
  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 0 }) {
        this.topBar()
        if (this.wide) {
          // 平板横屏：左画布（占剩余空间，始终更大）+ 右工具栏（固定窄栏）
          Row({ space: 0 }) {
            Column() {
              this.canvasArea()
            }
            .layoutWeight(1)
            .height('100%')
            this.toolPanel()
          }
          .width('100%')
          .layoutWeight(1)
          .alignItems(VerticalAlign.Top)
        } else {
          Column() {
            this.canvasArea()
          }
          .width('100%')
          .layoutWeight(1)
          this.toolBar()
        }
      }
      .width('100%')
      .height('100%')
      .padding({ top: this.safeTop, bottom: this.safeBottom, left: this.safeLeft, right: this.safeRight })
      .backgroundColor($r('app.color.color_bg_page'))
      .onAreaChange((_old: Area, newArea: Area) => { this.applyLayout(newArea); })
      .bindSheet($$this.showExport, this.exportPanel(), {
        height: SheetSize.FIT_CONTENT,
        dragBar: true,
        showClose: true,
        backgroundColor: $r('app.color.color_bg_card'),
        onWillDismiss: (action: DismissSheetAction) => {
          if (!this.busy) {
            action.dismiss();
          }
        }
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.color_bg_page'))
  }

  /**
   * 按窗口尺寸切换布局：lg 断点（>=840vp）且明显横向时用双栏。
   * 右侧栏宽度取窗口 26% 并夹在 300~380vp，画布拿走剩余空间（约 62%~74%）。
   */
  private applyLayout(area: Area): void {
    const w = EditorPage.toNum(area.width);
    const h = EditorPage.toNum(area.height);
    if (w <= 0 || h <= 0) {
      return;
    }
    const wide = w >= 840 && w > h * 1.15;
    if (wide !== this.wide) {
      this.wide = wide;
    }
    const panelW = Math.round(Math.min(380, Math.max(300, w * 0.26)));
    if (panelW !== this.panelW) {
      this.panelW = panelW;
    }
  }

  @Builder
  private canvasArea() {
    Stack({ alignContent: Alignment.Center }) {
      Canvas(this.checkerCtx)
        .width('100%').height('100%')
        .hitTestBehavior(HitTestMode.None)
        .onReady(() => { this.onCanvasReady(); })
      Canvas(this.baseCtx)
        .width('100%').height('100%')
        .hitTestBehavior(HitTestMode.None)
        .onReady(() => { this.onCanvasReady(); })
      Canvas(this.textCtx)
        .width('100%').height('100%')
        .hitTestBehavior(HitTestMode.None)
        .onReady(() => { this.onCanvasReady(); })
      Canvas(this.ringCtx)
        .width('100%').height('100%')
        .hitTestBehavior(HitTestMode.None)
        .onReady(() => { this.onCanvasReady(); })
      if (!this.hasImage && !this.busy) {
        // 抠图失败/无结果时才出现的空态：面板里的「重新抠图」已移除，改由这里兜底重试
        Column({ space: 12 }) {
          Text($r('app.string.tip_need_segment'))
            .fontSize(13).lineHeight(19).textAlign(TextAlign.Center)
            .fontColor($r('app.color.color_text_secondary'))
          Button($r('app.string.btn_ai_again'), { type: ButtonType.Capsule })
            .id('aiAgainButton')
            .height(36).padding({ left: 18, right: 18 }).fontSize(13)
            .fontColor($r('app.color.color_on_accent'))
            .backgroundColor($r('app.color.color_accent'))
            .onClick(() => { this.runAiSegmentation(); })
        }
        .padding({ left: 20, right: 20, top: 18, bottom: 18 })
        .backgroundColor($r('app.color.color_bg_card'))
        .borderRadius(18)
      }
      if (this.busy) {
        Column({ space: 14 }) {
          LoadingProgress().width(36).height(36).color($r('app.color.color_accent'))
          Text(this.busyText)
            .fontSize(14)
            .fontColor($r('app.color.color_text_primary'))
        }
        .padding(26)
        .backgroundColor($r('app.color.color_bg_card'))
        .borderRadius(24)
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .id('editorCanvas')
    .width('100%')
    .height('100%')
    .clip(true)
    .onTouch((ev: TouchEvent) => { this.onCanvasTouch(ev); })
    .onAreaChange((_old: Area, newArea: Area) => {
      const w = EditorPage.toNum(newArea.width);
      const h = EditorPage.toNum(newArea.height);
      if (w <= 0 || h <= 0 || (w === this.areaW && h === this.areaH)) {
        return;
      }
      this.cancelStroke();
      this.touches.clear();
      this.pinchActive = false;
      this.pinchDist = 0;
      this.areaW = w;
      this.areaH = h;
      this.refreshUnit();
      this.fitView();
      this.drawChecker();
      this.replayAll();
    })
  }

  private onCanvasReady(): void {
    this.canvasReady = true;
    this.refreshUnit();
    this.drawChecker();
    this.redrawBase();
  }

  private static toNum(lengthValue: Length): number {
    if (typeof lengthValue === 'number') {
      return lengthValue;
    }
    if (typeof lengthValue === 'string') {
      const parsed: number = parseFloat(lengthValue);
      return Number.isFinite(parsed) ? parsed : 0;
    }
    return 0;
  }

  @Builder
  private topBar() {
    Row({ space: 12 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(20)
          .fontColor([$r('app.color.color_text_primary')])
      }
      .width(44).height(44)
      .backgroundColor($r('app.color.color_bg_card'))
      .accessibilityText($r('app.string.btn_back'))
      .enabled(!this.busy)
      .onClick(() => { this.getUIContext().getRouter().back(); })
      Blank()
      this.undoRedoButtons()
      Button($r('app.string.btn_save_project'), { type: ButtonType.Capsule })
        .id('saveProjectButton')
        .height(this.wide ? 40 : 38)
        .padding(this.wide ? { left: 18, right: 18 } : { left: 13, right: 13 })
        .fontSize(14).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.color_text_primary'))
        .backgroundColor($r('app.color.color_bg_card'))
        .enabled(this.hasImage && !this.busy)
        .onClick(() => { this.saveToLibrary(); })
      Button($r('app.string.btn_export'), { type: ButtonType.Capsule })
        .id('exportButton')
        .height(this.wide ? 40 : 38)
        .padding(this.wide ? { left: 20, right: 20 } : { left: 14, right: 14 })
        .fontSize(14).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.color_on_accent'))
        .backgroundColor($r('app.color.color_accent'))
        .enabled(this.hasImage && !this.busy)
        .onClick(() => { this.showExport = true; })
    }
    .width('100%')
    .padding({ top: 8, bottom: 14, left: 18, right: 18 })
  }

  /**
   * 顶栏撤销/重做：紧贴导出按钮左侧，圆形图标按钮（竖屏小一号、横屏大一号）。
   * 和工具按钮一样必须零参 —— 多参 @Builder 会按值捕获，禁用态永远不刷新。
   */
  @Builder
  private undoRedoButtons() {
    Row({ space: 6 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.arrow_counterclockwise'))
          .fontSize(this.wide ? 19 : 17)
          .fontColor([this.canUndo ? $r('app.color.color_text_primary') : $r('app.color.color_text_disabled')])
      }
      .id('undoButton')
      .width(this.wide ? 40 : 34)
      .height(this.wide ? 40 : 34)
      .backgroundColor($r('app.color.color_bg_card'))
      .accessibilityText($r('app.string.btn_undo'))
      .enabled(this.canUndo && !this.busy)
      .onClick(() => { this.onUndo(); })

      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(this.wide ? 19 : 17)
          .fontColor([this.canRedo ? $r('app.color.color_text_primary') : $r('app.color.color_text_disabled')])
      }
      .id('redoButton')
      .width(this.wide ? 40 : 34)
      .height(this.wide ? 40 : 34)
      .backgroundColor($r('app.color.color_bg_card'))
      .accessibilityText($r('app.string.btn_redo'))
      .enabled(this.canRedo && !this.busy)
      .onClick(() => { this.onRedo(); })
    }
  }

  /**
   * 工具/形状按钮一律写成**零参数** @Builder：
   * 多参数 @Builder 会按值捕获状态，初始化后不再随状态刷新
   * （表现为「明明 hasImage 已经是 true，按钮还是灰的」）。
   * 零参数 builder 与 topBar() 同款，内部读到的状态会正常驱动刷新。
   */
  @Builder
  private eraseToolButton() {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        SymbolGlyph($r('sys.symbol.eraser_line'))
          .fontSize(16)
          .fontColor([this.tool === CutoutTool.ERASE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary')])
        Text($r('app.string.btn_erase'))
          .fontSize(12).fontWeight(FontWeight.Medium)
          .fontColor(this.tool === CutoutTool.ERASE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
      }
    }
    .height(38)
    .layoutWeight(1)
    .padding({ left: 2, right: 2 })
    .backgroundColor(this.tool === CutoutTool.ERASE ? $r('app.color.color_accent') : $r('app.color.color_bg_toolbar'))
    .enabled(this.hasImage && !this.busy)
    .onClick(() => { this.selectTool(CutoutTool.ERASE); })
  }

  @Builder
  private restoreToolButton() {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        SymbolGlyph($r('sys.symbol.paintbrush'))
          .fontSize(16)
          .fontColor([this.tool === CutoutTool.RESTORE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary')])
        Text($r('app.string.btn_restore'))
          .fontSize(12).fontWeight(FontWeight.Medium)
          .fontColor(this.tool === CutoutTool.RESTORE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
      }
    }
    .height(38)
    .layoutWeight(1)
    .padding({ left: 2, right: 2 })
    .backgroundColor(this.tool === CutoutTool.RESTORE ? $r('app.color.color_accent') : $r('app.color.color_bg_toolbar'))
    .enabled(this.hasImage && !this.busy)
    .onClick(() => { this.selectTool(CutoutTool.RESTORE); })
  }

  @Builder
  private textToolButton() {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        Text('T')
          .fontSize(15).fontWeight(FontWeight.Bold)
          .fontColor(this.tool === CutoutTool.TEXT ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        Text($r('app.string.btn_text'))
          .fontSize(12).fontWeight(FontWeight.Medium)
          .fontColor(this.tool === CutoutTool.TEXT ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
      }
    }
    .height(38)
    .layoutWeight(1)
    .padding({ left: 2, right: 2 })
    .backgroundColor(this.tool === CutoutTool.TEXT ? $r('app.color.color_accent') : $r('app.color.color_bg_toolbar'))
    .enabled(this.hasImage && !this.busy)
    .onClick(() => { this.selectTool(CutoutTool.TEXT); })
  }

  @Builder
  private circleShapeButton() {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        Text('○')
          .fontSize(13).fontWeight(FontWeight.Medium)
          .fontColor(this.brushShape === BrushShape.CIRCLE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        Text($r('app.string.shape_circle'))
          .fontSize(12).fontWeight(FontWeight.Medium)
          .fontColor(this.brushShape === BrushShape.CIRCLE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
      }
    }
    .height(34)
    .layoutWeight(1)
    .padding({ left: 2, right: 2 })
    .backgroundColor(this.brushShape === BrushShape.CIRCLE ? $r('app.color.color_accent') : $r('app.color.color_bg_toolbar'))
    .enabled(this.hasImage && !this.busy)
    .onClick(() => { this.brushShape = BrushShape.CIRCLE; })
  }

  @Builder
  private squareShapeButton() {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        Text('□')
          .fontSize(13).fontWeight(FontWeight.Medium)
          .fontColor(this.brushShape === BrushShape.SQUARE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
        Text($r('app.string.shape_square'))
          .fontSize(12).fontWeight(FontWeight.Medium)
          .fontColor(this.brushShape === BrushShape.SQUARE ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
      }
    }
    .height(34)
    .layoutWeight(1)
    .padding({ left: 2, right: 2 })
    .backgroundColor(this.brushShape === BrushShape.SQUARE ? $r('app.color.color_accent') : $r('app.color.color_bg_toolbar'))
    .enabled(this.hasImage && !this.busy)
    .onClick(() => { this.brushShape = BrushShape.SQUARE; })
  }

  /** 笔刷预览直径：直径 1px→10vp、128px→40vp，夹在 44vp 的预览格里 */
  private brushPreviewSide(): number {
    return Math.max(6, Math.min(34, 6 + (this.brush * 2) * 28 / 128));
  }

  /** 笔刷参数（内联）：一行「形状预览 + 尺寸滑块 + 读数」，一行形状切换 */
  @Builder
  private brushOptions() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.brushShape === BrushShape.SQUARE) {
            Column()
              .width(this.brushPreviewSide())
              .height(this.brushPreviewSide())
              .borderRadius(2)
              .backgroundColor($r('app.color.color_accent_soft'))
              .border({ width: 1.5, color: $r('app.color.color_accent') })
          } else {
            Column()
              .width(this.brushPreviewSide())
              .height(this.brushPreviewSide())
              .borderRadius(999)
              .backgroundColor($r('app.color.color_accent_soft'))
              .border({ width: 1.5, color: $r('app.color.color_accent') })
          }
        }
        .width(44)
        .height(44)
        .backgroundColor($r('app.color.color_bg_toolbar'))
        .borderRadius(12)
        Slider({ value: this.brush, min: 0.5, max: 64, step: 0.5 })
          .id('brushSizeSlider')
          .layoutWeight(1)
          .selectedColor($r('app.color.color_accent'))
          .blockColor($r('app.color.color_accent'))
          .trackColor($r('app.color.color_divider'))
          .enabled(this.hasImage && !this.busy)
          .onChange((brushSize: number, _mode: SliderChangeMode) => { this.brush = brushSize; })
        Text((this.brush * 2).toFixed(0) + 'px')
          .width(42)
          .fontSize(12).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.color_text_primary'))
          .textAlign(TextAlign.End)
      }
      .width('100%')
      Row({ space: 6 }) {
        this.circleShapeButton()
        this.squareShapeButton()
      }
      .width('100%')
    }
    .width('100%')
  }

  /**
   * 文字参数（内联）：点图片选位置 → 直接输入就上了画布，没有「添加 / 完成」按钮；
   * 选中已有文字改样式、拖动改位置，全部实时生效。
   */
  @Builder
  private textOptions() {
    Column({ space: 8 }) {
      if (this.textMode === TEXT_IDLE) {
        Text($r('app.string.tip_text_pick'))
          .width('100%').fontSize(11).lineHeight(16)
          .fontColor($r('app.color.color_text_secondary'))
      } else {
        Row({ space: 6 }) {
          Text(this.selTextEmpty() ? $r('app.string.label_text_new')
            : $r('app.string.label_text_editing'))
            .fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.color_accent'))
          Blank()
          Text($r('app.string.tip_text_live'))
            .fontSize(10).fontColor($r('app.color.color_text_secondary'))
        }
        .width('100%')
        TextInput({ text: this.textDraft, placeholder: $r('app.string.label_text_hint') })
          .id('textInput')
          .width('100%')
          .height(38)
          .fontSize(13)
          .fontColor($r('app.color.color_text_primary'))
          .placeholderColor($r('app.color.color_text_secondary'))
          .backgroundColor($r('app.color.color_bg_toolbar'))
          .borderRadius(10)
          .enterKeyType(EnterKeyType.Done)
          .onChange((value: string) => { this.onTextDraftChange(value); })
          .onSubmit(() => { this.exitTextEdit(); })
        Row({ space: 8 }) {
          Text($r('app.string.label_text_size'))
            .fontSize(11).fontColor($r('app.color.color_text_secondary'))
          Slider({ value: this.textSize, min: 12, max: EditorPage.TEXT_SIZE_MAX, step: 1 })
            .id('textSizeSlider')
            .layoutWeight(1)
            .selectedColor($r('app.color.color_accent'))
            .blockColor($r('app.color.color_accent'))
            .trackColor($r('app.color.color_divider'))
            .enabled(this.hasImage && !this.busy)
            .onChange((value: number) => { this.setTextSize(value); })
          Text(Math.round(this.textSize) + 'px')
            .width(44)
            .fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.color_text_primary'))
            .textAlign(TextAlign.End)
        }
        .width('100%')
        // ---- 字体颜色：只改文字本身，圆形取色块 ----
        Row({ space: 6 }) {
          Text($r('app.string.label_text_color'))
            .fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Column()
            .width(12).height(12).borderRadius(6)
            .backgroundColor(this.textColor)
            .border({ width: 1, color: $r('app.color.color_divider') })
          Text(this.textColor.toUpperCase())
            .fontSize(10).fontColor($r('app.color.color_text_secondary'))
        }
        .width('100%')
        Row({ space: 10 }) {
          Canvas(this.colorCtx)
            .id('colorWheel')
            .width(this.wide ? 92 : 76)
            .height(this.wide ? 92 : 76)
            .onReady(() => {
              this.wheelReady = true;
              this.drawWheel();
            })
            .onTouch((ev: TouchEvent) => {
              // 取色期间锁住外层参数列表的滚动
              if (ev.type === TouchType.Down) {
                this.holdPanelScroll(true);
              }
              if (ev.type === TouchType.Down || ev.type === TouchType.Move) {
                const touch = ev.touches[0];
                if (touch) {
                  this.pickWheelColor(touch.x, touch.y, this.colorCtx, false);
                }
              }
              if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
                this.holdPanelScroll(false);
              }
            })
          Column({ space: 6 }) {
            Row() {
              Text($r('app.string.label_text_brightness'))
                .fontSize(11).fontColor($r('app.color.color_text_secondary'))
              Blank()
              Text(Math.round(this.wheelV * 100) + '%')
                .fontSize(11).fontColor($r('app.color.color_text_primary'))
            }
            .width('100%')
            Slider({ value: this.wheelV, min: 0.05, max: 1, step: 0.01 })
              .id('textBrightnessSlider')
              .width('100%')
              .selectedColor($r('app.color.color_accent'))
              .blockColor($r('app.color.color_accent'))
              .trackColor($r('app.color.color_divider'))
              .onTouch((ev: TouchEvent) => {
                if (ev.type === TouchType.Down) {
                  this.holdPanelScroll(true);
                } else if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
                  this.holdPanelScroll(false);
                }
              })
              .onChange((value: number) => { this.setWheelValue(value); })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(EditorPage.TEXT_PRESETS, (color: string) => {
                Column()
                  .width(18).height(18).borderRadius(9)
                  .backgroundColor(color)
                  .border({ width: 1, color: $r('app.color.color_divider') })
                  .margin({ right: 5, bottom: 5 })
                  .onClick(() => { this.setPreset(color); })
              }, (color: string) => color)
            }
            .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)
        Divider().color($r('app.color.color_divider')).strokeWidth(1)
        // ---- 文字背景：自己一套色轮 / 明度 / 预设，和上面的字色互不影响 ----
        Row({ space: 6 }) {
          Text($r('app.string.label_text_bg'))
            .fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.color_text_primary'))
          Blank()
          Text(this.bgLabel())
            .fontSize(10).fontColor($r('app.color.color_text_secondary'))
          Button($r('app.string.label_bg_none'), { type: ButtonType.Capsule })
            .id('bgNoneButton')
            .height(24).fontSize(10).padding({ left: 8, right: 8 })
            .fontColor(this.textBg.length === 0 ? $r('app.color.color_on_accent') : $r('app.color.color_text_secondary'))
            .backgroundColor(this.textBg.length === 0 ? $r('app.color.color_accent') : $r('app.color.color_bg_toolbar'))
            .onClick(() => { this.applyBgColor(''); })
        }
        .width('100%')
        Row({ space: 10 }) {
          Canvas(this.bgColorCtx)
            .id('bgColorWheel')
            .width(this.wide ? 92 : 76)
            .height(this.wide ? 92 : 76)
            .onReady(() => {
              this.drawBgWheel();
            })
            .onTouch((ev: TouchEvent) => {
              // 取色期间锁住外层参数列表的滚动
              if (ev.type === TouchType.Down) {
                this.holdPanelScroll(true);
              }
              if (ev.type === TouchType.Down || ev.type === TouchType.Move) {
                const touch = ev.touches[0];
                if (touch) {
                  this.pickWheelColor(touch.x, touch.y, this.bgColorCtx, true);
                }
              }
              if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
                this.holdPanelScroll(false);
              }
            })
          Column({ space: 6 }) {
            Row() {
              Text($r('app.string.label_text_brightness'))
                .fontSize(11).fontColor($r('app.color.color_text_secondary'))
              Blank()
              Text(Math.round(this.bgV * 100) + '%')
                .fontSize(11).fontColor($r('app.color.color_text_primary'))
            }
            .width('100%')
            Slider({ value: this.bgV, min: 0.05, max: 1, step: 0.01 })
              .id('bgBrightnessSlider')
              .width('100%')
              .selectedColor($r('app.color.color_accent'))
              .blockColor($r('app.color.color_accent'))
              .trackColor($r('app.color.color_divider'))
              .onTouch((ev: TouchEvent) => {
                if (ev.type === TouchType.Down) {
                  this.holdPanelScroll(true);
                } else if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
                  this.holdPanelScroll(false);
                }
              })
              .onChange((value: number) => { this.setBgWheelValue(value); })
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(EditorPage.TEXT_BG_PRESETS, (color: string) => {
                Column()
                  .width(18).height(18).borderRadius(9)
                  .backgroundColor(color)
                  .border({
                    width: this.textBg === color ? 2 : 1,
                    color: this.textBg === color ? $r('app.color.color_accent') : $r('app.color.color_divider')
                  })
                  .margin({ right: 5, bottom: 5 })
                  .onClick(() => { this.applyBgColor(color); })
              }, (color: string) => color)
            }
            .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)
        Row({ space: 8 }) {
          Text(this.selTextEmpty() ? $r('app.string.tip_text_auto') : $r('app.string.tip_text_drag'))
            .fontSize(10).lineHeight(14).layoutWeight(1)
            .fontColor($r('app.color.color_text_secondary'))
          if (!this.selTextEmpty()) {
            Button($r('app.string.btn_text_delete'), { type: ButtonType.Capsule })
              .id('textDeleteButton')
              .height(32).fontSize(12).padding({ left: 14, right: 14 })
              .fontColor($r('app.color.color_text_secondary'))
              .backgroundColor($r('app.color.color_bg_toolbar'))
              .onClick(() => { this.deleteSelectedText(); })
          }
        }
        .width('100%')
      }
    }
    .width('100%')
  }

  /**
   * 横屏平板的右侧工具栏：工具行 → 随工具切换的参数区（内联，不弹窗）。
   * 只留「当前工具 + 它的参数」两段，低频动作（对比 / 重置 / 重新抠图 / 适配视图）与提示文案
   * 已全部移出，面板按内容高度收缩，不再撑满整列。
   */
  @Builder
  private toolPanel() {
    Column({ space: 8 }) {
      Row({ space: 6 }) {
        this.eraseToolButton()
        this.restoreToolButton()
        this.textToolButton()
      }
      .width('100%')

      if (this.tool === CutoutTool.TEXT) {
        this.textOptions()
      } else {
        this.brushOptions()
      }
    }
    .width(this.panelW)
    .padding({ left: 14, right: 14, top: 12, bottom: 14 })
    .margin({ left: 12, bottom: 4 })
    .backgroundColor($r('app.color.color_bg_card'))
    .borderRadius(24)
    .clip(true)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private toolBar() {
    Column({ space: 10 }) {
      Row({ space: 6 }) {
        this.eraseToolButton()
        this.restoreToolButton()
        this.textToolButton()
      }
      .width('100%')
      if (this.tool === CutoutTool.TEXT) {
        // 竖屏高度紧张：文字参数放进限高滚动区，避免把画布挤没
        Scroll() {
          this.textOptions()
        }
        .width('100%')
        .scrollBar(BarState.Off)
        // 在色轮 / 明度条上取色时锁住，否则调色会把列表一起拖着滑
        .enableScrollInteraction(!this.wheelDrag)
        .constraintSize({ maxHeight: 320 })
      } else {
        this.brushOptions()
      }
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 12, bottom: 10 })
    .backgroundColor($r('app.color.color_bg_card'))
  }

  @Builder
  private exportPanel() {
    Scroll() {
      Column({ space: 18 }) {
        Text($r('app.string.label_export_title'))
          .fontSize(24).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.color_text_primary'))
          .width('100%')
        Text($r('app.string.editor_export_intro'))
          .fontSize(13).lineHeight(20)
          .fontColor($r('app.color.color_text_secondary'))
          .width('100%')
        Row({ space: 10 }) {
          Button({ type: ButtonType.Normal }) {
            Column({ space: 5 }) {
              Text($r('app.string.label_format_png')).fontSize(18).fontWeight(FontWeight.Medium)
                .fontColor(this.exportFormat === ExportFormat.PNG ? $r('app.color.color_accent') : $r('app.color.color_text_primary'))
              Text($r('app.string.label_format_png_desc')).fontSize(11)
                .fontColor($r('app.color.color_text_secondary'))
            }.alignItems(HorizontalAlign.Start).width('100%')
          }
          .id('pngFormatButton')
          .layoutWeight(1).height(92).padding(16).borderRadius(18)
          .backgroundColor(this.exportFormat === ExportFormat.PNG ? $r('app.color.color_accent_soft') : $r('app.color.color_bg_toolbar'))
          .border({ width: 1, color: this.exportFormat === ExportFormat.PNG ? $r('app.color.color_accent') : $r('app.color.color_divider') })
          .enabled(!this.busy)
          .onClick(() => { this.exportFormat = ExportFormat.PNG; })
          Button({ type: ButtonType.Normal }) {
            Column({ space: 5 }) {
              Text($r('app.string.label_format_svg')).fontSize(18).fontWeight(FontWeight.Medium)
                .fontColor(this.exportFormat === ExportFormat.SVG ? $r('app.color.color_accent') : $r('app.color.color_text_primary'))
              Text($r('app.string.label_format_svg_desc')).fontSize(11)
                .fontColor($r('app.color.color_text_secondary'))
            }.alignItems(HorizontalAlign.Start).width('100%')
          }
          .id('svgFormatButton')
          .layoutWeight(1).height(92).padding(16).borderRadius(18)
          .backgroundColor(this.exportFormat === ExportFormat.SVG ? $r('app.color.color_accent_soft') : $r('app.color.color_bg_toolbar'))
          .border({ width: 1, color: this.exportFormat === ExportFormat.SVG ? $r('app.color.color_accent') : $r('app.color.color_divider') })
          .enabled(!this.busy)
          .onClick(() => { this.exportFormat = ExportFormat.SVG; })
        }
        .width('100%')
        if (this.exportFormat === ExportFormat.SVG) {
          Row({ space: 8 }) {
            Button($r('app.string.label_svg_mode_clip'), { type: ButtonType.Capsule })
              .height(42).layoutWeight(1).fontSize(12)
              .fontColor(this.svgMode === SvgMode.CLIP_IMAGE ? $r('app.color.color_accent') : $r('app.color.color_text_secondary'))
              .backgroundColor(this.svgMode === SvgMode.CLIP_IMAGE ? $r('app.color.color_accent_soft') : $r('app.color.color_bg_toolbar'))
              .enabled(!this.busy)
              .onClick(() => { this.svgMode = SvgMode.CLIP_IMAGE; })
            Button($r('app.string.label_svg_mode_solid'), { type: ButtonType.Capsule })
              .height(42).layoutWeight(1).fontSize(12)
              .fontColor(this.svgMode === SvgMode.SOLID ? $r('app.color.color_accent') : $r('app.color.color_text_secondary'))
              .backgroundColor(this.svgMode === SvgMode.SOLID ? $r('app.color.color_accent_soft') : $r('app.color.color_bg_toolbar'))
              .enabled(!this.busy)
              .onClick(() => { this.svgMode = SvgMode.SOLID; })
          }
          Text(this.svgMode === SvgMode.CLIP_IMAGE ? $r('app.string.label_svg_mode_clip_desc') : $r('app.string.label_svg_mode_solid_desc'))
            .width('100%').fontSize(12).lineHeight(18).fontColor($r('app.color.color_text_secondary'))
          Row({ space: 10 }) {
            Text($r('app.string.label_simplify')).fontSize(12).fontColor($r('app.color.color_text_secondary'))
            Slider({ value: this.simplify, min: 0.5, max: 4, step: 0.5 })
              .layoutWeight(1)
              .blockColor($r('app.color.color_accent')).selectedColor($r('app.color.color_accent'))
              .trackColor($r('app.color.color_divider'))
              .enabled(!this.busy)
              .onChange((simplifyAmount: number, _mode: SliderChangeMode) => { this.simplify = simplifyAmount; })
            Text(this.simplify <= 1 ? $r('app.string.label_simplify_fine') : $r('app.string.label_simplify_simple'))
              .fontSize(12).fontColor($r('app.color.color_text_secondary'))
          }
        }
        if (this.exportFormat === ExportFormat.PNG) {
          // PNG：SaveButton 安全部件授权后直存系统图库，无需选择保存位置
          Text($r('app.string.label_save_gallery_hint'))
            .width('100%').fontSize(12).lineHeight(18)
            .fontColor($r('app.color.color_text_secondary'))
          SaveButton({ icon: SaveIconStyle.FULL_FILLED, text: SaveDescription.SAVE_TO_GALLERY, buttonType: ButtonType.Capsule })
            .id('saveToGalleryButton')
            .width('100%').height(52)
            .fontSize(16).fontWeight(FontWeight.Medium)
            .backgroundColor($r('app.color.color_accent'))
            .fontColor($r('app.color.color_on_accent'))
            .enabled(!this.busy && this.hasImage)
            .onClick((_event: ClickEvent, result: SaveButtonOnClickResult) => {
              if (result === SaveButtonOnClickResult.SUCCESS) {
                this.doExportToGallery();
              } else {
                this.getUIContext().getPromptAction().showToast({
                  message: $r('app.string.toast_export_failed'),
                  duration: 2000
                });
              }
            })
        } else {
          Button(this.busy ? this.busyText : $r('app.string.btn_save'), { type: ButtonType.Capsule })
            .id('saveExportButton')
            .width('100%').height(52)
            .fontSize(16).fontWeight(FontWeight.Medium)
            .backgroundColor($r('app.color.color_accent'))
            .fontColor($r('app.color.color_on_accent'))
            .enabled(!this.busy && this.hasImage)
            .onClick(() => { this.doExport(); })
        }
      }
      .width('100%')
      .padding({ left: 24, right: 24, top: 20, bottom: 28 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
    .constraintSize({ maxHeight: 600 })
  }
}
