import { BrushShape, CutoutTool } from '../common/Constants';

/** 一笔是撤销/重做的原子单位；坐标和半径均为原图像素。 */
export class StrokeOp {
  tool: number;
  radius: number;
  points: number[];
  /** 0=圆，1=方。历史里带着形状，撤销重做后的笔迹形状不会变。 */
  shape: number;

  constructor(tool: number, radius: number, points: number[], shape: number = BrushShape.CIRCLE) {
    this.tool = tool;
    this.radius = radius;
    this.points = points.slice();
    this.shape = shape;
  }
}

/**
 * 画面、放大镜和导出共用的唯一 alpha 状态。
 * initial 是 AI 结果；source 是原图 alpha，恢复笔能找回 AI 误删的区域。
 * 未松手的笔画直接更新 cur；一笔完成才进入历史，取消则恢复该笔之前的状态。
 * 历史只存路径，不为每一笔长期保存整幅图像。
 */
export class MaskEngine {
  private w: number = 0;
  private h: number = 0;
  private initial: Uint8Array = new Uint8Array(0);
  private source: Uint8Array = new Uint8Array(0);
  private cur: Uint8Array = new Uint8Array(0);
  private ops: StrokeOp[] = [];
  private redoStack: StrokeOp[] = [];
  private active: StrokeOp | undefined = undefined;
  private beforeStroke: Uint8Array | undefined = undefined;
  private strokeChanged: boolean = false;

  init(w: number, h: number, origAlpha: Uint8Array, sourceAlpha?: Uint8Array): void {
    if (!Number.isSafeInteger(w) || !Number.isSafeInteger(h) || w <= 0 || h <= 0 ||
      !Number.isSafeInteger(w * h) || origAlpha.length !== w * h ||
      (sourceAlpha !== undefined && sourceAlpha.length !== w * h)) {
      throw new RangeError('Mask dimensions and alpha lengths must match');
    }
    this.w = w;
    this.h = h;
    this.initial = new Uint8Array(origAlpha);
    this.source = new Uint8Array(sourceAlpha === undefined ? origAlpha : sourceAlpha);
    for (let i = 0; i < this.initial.length; i++) {
      this.initial[i] = Math.min(this.initial[i], this.source[i]);
    }
    this.cur = new Uint8Array(this.initial);
    this.ops = [];
    this.redoStack = [];
    this.clearActive();
  }

  /** 清空所有编辑，回到 AI 分割的初始状态。 */
  reset(): void {
    this.cur = new Uint8Array(this.initial);
    this.ops = [];
    this.redoStack = [];
    this.clearActive();
  }

  get opCount(): number {
    return this.ops.length;
  }

  canUndo(): boolean {
    return this.ops.length > 0;
  }

  canRedo(): boolean {
    return this.redoStack.length > 0;
  }

  currentAlpha(): Uint8Array {
    return new Uint8Array(this.cur);
  }

  /** 只读借用，包含正在绘制的一笔；调用方不得写入。 */
  alphaRef(): Uint8Array {
    return this.cur;
  }

  beginStroke(tool: number, radius: number, x: number, y: number,
    shape: number = BrushShape.CIRCLE): boolean {
    this.cancelStroke();
    const op = new StrokeOp(tool, radius, [x, y], shape);
    if (!this.validOp(op)) {
      return false;
    }
    this.beforeStroke = new Uint8Array(this.cur);
    this.active = op;
    this.strokeChanged = this.applyOp(this.cur, op);
    return true;
  }

  extendStroke(x: number, y: number): boolean {
    const op = this.active;
    if (op === undefined || !Number.isFinite(x) || !Number.isFinite(y)) {
      return false;
    }
    const last = op.points.length - 2;
    const ax = op.points[last];
    const ay = op.points[last + 1];
    if (ax === x && ay === y) {
      return false;
    }
    op.points.push(x, y);
    const changed = this.applySegment(this.cur, op.tool, op.radius, op.shape, ax, ay, x, y);
    this.strokeChanged = this.strokeChanged || changed;
    return changed;
  }

  /** 一次按下至抬起只提交一步；擦到透明处等无变化操作保留重做栈。 */
  commitStroke(): boolean {
    const op = this.active;
    const changed = this.strokeChanged;
    if (op !== undefined && changed) {
      this.ops.push(new StrokeOp(op.tool, op.radius, op.points, op.shape));
      this.redoStack = [];
    }
    this.clearActive();
    return op !== undefined && changed;
  }

  cancelStroke(): boolean {
    if (this.active === undefined) {
      return false;
    }
    if (this.beforeStroke !== undefined) {
      this.cur = this.beforeStroke;
    }
    this.clearActive();
    return true;
  }

  /** 兼容调用方提交整笔路径；复制输入，避免外部数组改变历史。 */
  push(op: StrokeOp): void {
    this.cancelStroke();
    if (!this.validOp(op)) {
      return;
    }
    const saved = new StrokeOp(op.tool, op.radius, op.points, op.shape);
    if (this.applyOp(this.cur, saved)) {
      this.ops.push(saved);
      this.redoStack = [];
    }
  }

  applyTo(alpha: Uint8Array, op: StrokeOp): void {
    if (alpha.length !== this.w * this.h) {
      throw new RangeError('Target alpha length must match the mask');
    }
    if (this.validOp(op)) {
      this.applyOp(alpha, op);
    }
  }

  undo(): boolean {
    this.cancelStroke();
    const op = this.ops.pop();
    if (op === undefined) {
      return false;
    }
    this.redoStack.push(op);
    this.replay();
    return true;
  }

  redo(): boolean {
    this.cancelStroke();
    const op = this.redoStack.pop();
    if (op === undefined) {
      return false;
    }
    this.ops.push(op);
    this.applyOp(this.cur, op);
    return true;
  }

  /** 深拷贝快照；外部修改不会污染撤销/重做。 */
  opsSnapshot(): StrokeOp[] {
    return this.ops.map((op: StrokeOp): StrokeOp => new StrokeOp(op.tool, op.radius, op.points, op.shape));
  }

  private clearActive(): void {
    this.active = undefined;
    this.beforeStroke = undefined;
    this.strokeChanged = false;
  }

  private replay(): void {
    this.cur = new Uint8Array(this.initial);
    for (let i = 0; i < this.ops.length; i++) {
      this.applyOp(this.cur, this.ops[i]);
    }
  }

  private validOp(op: StrokeOp): boolean {
    if (this.w <= 0 || this.h <= 0 ||
      (op.tool !== CutoutTool.ERASE && op.tool !== CutoutTool.RESTORE) ||
      (op.shape !== BrushShape.CIRCLE && op.shape !== BrushShape.SQUARE) ||
      !Number.isFinite(op.radius) || op.radius <= 0 ||
      op.points.length < 2 || op.points.length % 2 !== 0) {
      return false;
    }
    for (let i = 0; i < op.points.length; i++) {
      if (!Number.isFinite(op.points[i])) {
        return false;
      }
    }
    return true;
  }

  private applyOp(alpha: Uint8Array, op: StrokeOp): boolean {
    const pts = op.points;
    // 零长度线段就是精确的圆，不人为补点或延长单点恢复范围。
    if (pts.length === 2) {
      return this.applySegment(alpha, op.tool, op.radius, op.shape, pts[0], pts[1], pts[0], pts[1]);
    }
    let changed = false;
    for (let i = 0; i < pts.length - 2; i += 2) {
      const segmentChanged = this.applySegment(alpha, op.tool, op.radius, op.shape,
        pts[i], pts[i + 1], pts[i + 2], pts[i + 3]);
      changed = changed || segmentChanged;
    }
    return changed;
  }

  /**
   * 仅扫描胶囊（方形时为正方形并集）外接矩形；按像素中心到线段最近点判定覆盖。
   * 圆笔刷用欧氏距离，方笔刷用切比雪夫距离 max(|dx|,|dy|) —— 也就是把正方形沿笔迹扫一遍，
   * 得到的是真正的方形笔迹（不是圆形套方框），撤销重做后形状不变。
   */
  private applySegment(alpha: Uint8Array, tool: number, radius: number, shape: number,
    ax: number, ay: number, bx: number, by: number): boolean {
    const r = Math.max(0.5, radius);
    const r2 = r * r;
    const square = shape === BrushShape.SQUARE;
    const minX = Math.max(0, Math.floor(Math.min(ax, bx) - r));
    const maxX = Math.min(this.w - 1, Math.ceil(Math.max(ax, bx) + r));
    const minY = Math.max(0, Math.floor(Math.min(ay, by) - r));
    const maxY = Math.min(this.h - 1, Math.ceil(Math.max(ay, by) + r));
    const dx = bx - ax;
    const dy = by - ay;
    const len2 = dx * dx + dy * dy;
    let changed = false;
    for (let y = minY; y <= maxY; y++) {
      for (let x = minX; x <= maxX; x++) {
        const px = x + 0.5;
        const py = y + 0.5;
        const t = len2 > 0 ? Math.max(0, Math.min(1, ((px - ax) * dx + (py - ay) * dy) / len2)) : 0;
        const qx = ax + t * dx - px;
        const qy = ay + t * dy - py;
        const hit = square
          ? (Math.abs(qx) <= r && Math.abs(qy) <= r)
          : (qx * qx + qy * qy <= r2);
        if (hit) {
          const idx = y * this.w + x;
          const next = tool === CutoutTool.ERASE ? 0 : this.source[idx];
          if (alpha[idx] !== next) {
            alpha[idx] = next;
            changed = true;
          }
        }
      }
    }
    return changed;
  }
}
