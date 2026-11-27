/**
 * 位图掩码 → SVG 矢量路径。
 *
 * 流程：Marching Squares 提取轮廓（在 alpha 场做阈值插值，亚像素精度）
 *      → 缝合为闭合环（外轮廓与孔洞环都产出，SVG 用 evenodd 填充规则区分）
 *      → Douglas-Peucker 折线简化
 *      → Catmull-Rom 转三次贝塞尔平滑
 */
export class Vectorizer {
  /** 提取全部轮廓环，返回扁平化点数组 [x0,y0,x1,y1,...] 的列表 */
  static traceContours(alpha: Uint8Array, w: number, h: number, threshold: number): number[][] {
    if (w < 1 || h < 1 || !Number.isInteger(w) || !Number.isInteger(h) ||
      alpha.length !== w * h || !Number.isFinite(threshold) || threshold <= 0 || threshold > 255) {
      return [];
    }
    // Marching Squares needs a transparent neighbour outside every image edge.
    // Without this border, a subject touching an edge creates an open contour that is discarded.
    const paddedW = w + 2;
    const paddedH = h + 2;
    const padded = new Uint8Array(paddedW * paddedH);
    for (let y = 0; y < h; y++) {
      for (let x = 0; x < w; x++) {
        padded[(y + 1) * paddedW + x + 1] = alpha[y * w + x];
      }
    }
    const loops = Vectorizer.tracePaddedContours(padded, paddedW, paddedH, threshold);
    for (let i = 0; i < loops.length; i++) {
      for (let j = 0; j < loops[i].length; j++) {
        // Samples represent pixel centres: padded index 1 is image coordinate 0.5.
        // This keeps the traced boundary inside the original [0,w] × [0,h] canvas.
        loops[i][j] -= 0.5;
      }
    }
    return loops;
  }

  private static tracePaddedContours(alpha: Uint8Array, w: number, h: number,
    threshold: number): number[][] {
    const loops: number[][] = [];
    // 线段表：每段 8 个数 = [k1x,k1y,k2x,k2y, x1,y1,x2,y2]
    // 前 4 个为量化键（×8 取整，保证相邻格共享边得到同一键），后 4 个为实际坐标
    const segs: number[] = [];
    const keyMap: Map<string, number[]> = new Map();

    const addSeg = (k1x: number, k1y: number, k2x: number, k2y: number,
      x1: number, y1: number, x2: number, y2: number): void => {
      const idx = segs.length / 8;
      segs.push(k1x, k1y, k2x, k2y, x1, y1, x2, y2);
      const ka = k1x + ',' + k1y;
      const kb = k2x + ',' + k2y;
      let la = keyMap.get(ka);
      if (!la) {
        la = [];
        keyMap.set(ka, la);
      }
      la.push(idx);
      let lb = keyMap.get(kb);
      if (!lb) {
        lb = [];
        keyMap.set(kb, lb);
      }
      lb.push(idx);
    };

    // 边上按阈值插值的交叉点：返回 [qx,qy,x,y]
    const cross = (xa: number, ya: number, xb: number, yb: number): number[] => {
      const va = alpha[ya * w + xa];
      const vb = alpha[yb * w + xb];
      let t = 0.5;
      if (vb !== va) {
        t = (threshold - va) / (vb - va);
        if (t < 0) {
          t = 0;
        } else if (t > 1) {
          t = 1;
        }
      }
      const x = xa + (xb - xa) * t;
      const y = ya + (yb - ya) * t;
      return [Math.round(x * 8), Math.round(y * 8), x, y];
    };

    for (let y = 0; y < h - 1; y++) {
      const rowA = y * w;
      const rowB = (y + 1) * w;
      for (let x = 0; x < w - 1; x++) {
        const va = alpha[rowA + x];
        const vb = alpha[rowA + x + 1];
        const vc = alpha[rowB + x + 1];
        const vd = alpha[rowB + x];
        const a = va >= threshold;
        const b = vb >= threshold;
        const c = vc >= threshold;
        const d = vd >= threshold;
        const code = (a ? 1 : 0) | (b ? 2 : 0) | (c ? 4 : 0) | (d ? 8 : 0);
        if (code === 0 || code === 15) {
          continue;
        }
        const top = a !== b ? cross(x, y, x + 1, y) : undefined;
        const right = b !== c ? cross(x + 1, y, x + 1, y + 1) : undefined;
        const bottom = c !== d ? cross(x + 1, y + 1, x, y + 1) : undefined;
        const left = d !== a ? cross(x, y + 1, x, y) : undefined;
        const emit = (p: number[] | undefined, q: number[] | undefined): void => {
          if (p && q) {
            addSeg(p[0], p[1], q[0], q[1], p[2], p[3], q[2], q[3]);
          }
        };
        switch (code) {
          case 1:
            emit(top, left);
            break;
          case 2:
            emit(top, right);
            break;
          case 3:
            emit(left, right);
            break;
          case 4:
            emit(right, bottom);
            break;
          case 5: {
            // 鞍点：按中心值决定连通方式
            const center = (va + vb + vc + vd) / 4;
            if (center >= threshold) {
              emit(top, right);
              emit(left, bottom);
            } else {
              emit(top, left);
              emit(right, bottom);
            }
            break;
          }
          case 6:
            emit(top, bottom);
            break;
          case 7:
            emit(left, bottom);
            break;
          case 8:
            emit(bottom, left);
            break;
          case 9:
            emit(top, bottom);
            break;
          case 10: {
            const center = (va + vb + vc + vd) / 4;
            if (center >= threshold) {
              emit(top, left);
              emit(right, bottom);
            } else {
              emit(top, right);
              emit(left, bottom);
            }
            break;
          }
          case 11:
            emit(right, bottom);
            break;
          case 12:
            emit(left, right);
            break;
          case 13:
            emit(top, right);
            break;
          case 14:
            emit(top, left);
            break;
          default:
            break;
        }
      }
    }

    const total = segs.length / 8;
    const used = new Array<boolean>(total).fill(false);
    for (let s = 0; s < total; s++) {
      if (used[s]) {
        continue;
      }
      used[s] = true;
      const startKx = segs[s * 8];
      const startKy = segs[s * 8 + 1];
      const loop: number[] = [segs[s * 8 + 4], segs[s * 8 + 5], segs[s * 8 + 6], segs[s * 8 + 7]];
      let curKx = segs[s * 8 + 2];
      let curKy = segs[s * 8 + 3];
      let guard = 0;
      while ((curKx !== startKx || curKy !== startKy) && guard <= total) {
        guard++;
        const incident = keyMap.get(curKx + ',' + curKy);
        if (!incident) {
          break;
        }
        let next = -1;
        for (let j = 0; j < incident.length; j++) {
          if (!used[incident[j]]) {
            next = incident[j];
            break;
          }
        }
        if (next < 0) {
          break;
        }
        used[next] = true;
        const o = next * 8;
        if (segs[o] === curKx && segs[o + 1] === curKy) {
          loop.push(segs[o + 6], segs[o + 7]);
          curKx = segs[o + 2];
          curKy = segs[o + 3];
        } else {
          loop.push(segs[o + 4], segs[o + 5]);
          curKx = segs[o];
          curKy = segs[o + 1];
        }
      }
      const closed = curKx === startKx && curKy === startKy;
      if (closed && loop.length >= 8) {
        loops.push(loop);
      }
    }
    return loops;
  }

  /** 生成完整 SVG path 的 d 属性（所有轮廓环拼接，配合 fill-rule="evenodd"） */
  static buildPathData(alpha: Uint8Array, w: number, h: number,
    threshold: number, epsilon: number, smooth: boolean): string {
    const loops = Vectorizer.traceContours(alpha, w, h, threshold);
    const parts: string[] = [];
    for (let i = 0; i < loops.length; i++) {
      const simplified = Vectorizer.simplifyClosed(loops[i], epsilon);
      const d = Vectorizer.loopToPath(simplified, smooth);
      if (d.length > 0) {
        parts.push(d);
      }
    }
    return parts.join(' ');
  }

  /** 闭合环 Douglas-Peucker 简化；返回不含重复首点的环 */
  private static simplifyClosed(points: number[], epsilon: number): number[] {
    const n = points.length / 2;
    if (n < 3) {
      return [];
    }
    if (epsilon <= 0) {
      const out = points.slice();
      out.pop();
      out.pop();
      return out;
    }
    const pts = points.concat([points[0], points[1]]);
    const m = pts.length / 2;
    const keep = new Array<boolean>(m).fill(false);
    keep[0] = true;
    keep[m - 1] = true;
    const stack: number[] = [0, m - 1];
    while (stack.length >= 2) {
      const e = stack.pop() as number;
      const s0 = stack.pop() as number;
      let maxD = -1;
      let idx = -1;
      for (let i = s0 + 1; i < e; i++) {
        const d = Vectorizer.perpDist(pts, s0, e, i);
        if (d > maxD) {
          maxD = d;
          idx = i;
        }
      }
      if (idx > 0 && maxD > epsilon) {
        keep[idx] = true;
        stack.push(s0, idx);
        stack.push(idx, e);
      }
    }
    const out: number[] = [];
    for (let i = 0; i < m - 1; i++) {
      if (keep[i]) {
        out.push(pts[i * 2], pts[i * 2 + 1]);
      }
    }
    if (out.length < 6) {
      // A large tolerance must not silently delete a small island or a small hole.
      return points.slice(0, points.length - 2);
    }
    return out;
  }

  /** 点 k 到线段 i-j 的垂距 */
  private static perpDist(pts: number[], i: number, j: number, k: number): number {
    const ax = pts[i * 2];
    const ay = pts[i * 2 + 1];
    const bx = pts[j * 2];
    const by = pts[j * 2 + 1];
    const px = pts[k * 2];
    const py = pts[k * 2 + 1];
    const dx = bx - ax;
    const dy = by - ay;
    const len2 = dx * dx + dy * dy;
    if (len2 === 0) {
      return Math.sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay));
    }
    let t = ((px - ax) * dx + (py - ay) * dy) / len2;
    t = t < 0 ? 0 : (t > 1 ? 1 : t);
    const qx = ax + t * dx;
    const qy = ay + t * dy;
    return Math.sqrt((px - qx) * (px - qx) + (py - qy) * (py - qy));
  }

  /** 闭合环 → path d（Catmull-Rom 转三次贝塞尔） */
  private static loopToPath(p: number[], smooth: boolean): string {
    const n = p.length / 2;
    if (n < 3) {
      return '';
    }
    let d = 'M' + Vectorizer.fmt(p[0]) + ' ' + Vectorizer.fmt(p[1]);
    if (!smooth) {
      for (let i = 1; i < n; i++) {
        d += 'L' + Vectorizer.fmt(p[i * 2]) + ' ' + Vectorizer.fmt(p[i * 2 + 1]);
      }
      d += 'Z';
      return d;
    }
    for (let i = 0; i < n; i++) {
      const i0 = (i - 1 + n) % n;
      const i1 = i;
      const i2 = (i + 1) % n;
      const i3 = (i + 2) % n;
      const x0 = p[i0 * 2];
      const y0 = p[i0 * 2 + 1];
      const x1 = p[i1 * 2];
      const y1 = p[i1 * 2 + 1];
      const x2 = p[i2 * 2];
      const y2 = p[i2 * 2 + 1];
      const x3 = p[i3 * 2];
      const y3 = p[i3 * 2 + 1];
      // Catmull-Rom 切线按「第 i1→i2 段长度的 1/3」钳位：简化后的顶点间距很不均匀，
      // 不钳位会把控制点甩到几百像素外（实测 1440 宽的图出现 -239 的负坐标），
      // 直边被拱成波浪、甚至自交出细缝，路径体积也跟着虚高。
      const seg = Math.sqrt((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1));
      const lim = seg / 3;
      let fax = (x2 - x0) / 6;
      let fay = (y2 - y0) / 6;
      const la = Math.sqrt(fax * fax + fay * fay);
      if (la > lim) {
        fax = fax * lim / la;
        fay = fay * lim / la;
      }
      let fbx = (x3 - x1) / 6;
      let fby = (y3 - y1) / 6;
      const lb = Math.sqrt(fbx * fbx + fby * fby);
      if (lb > lim) {
        fbx = fbx * lim / lb;
        fby = fby * lim / lb;
      }
      const c1x = x1 + fax;
      const c1y = y1 + fay;
      const c2x = x2 - fbx;
      const c2y = y2 - fby;
      d += 'C' + Vectorizer.fmt(c1x) + ' ' + Vectorizer.fmt(c1y) +
        ' ' + Vectorizer.fmt(c2x) + ' ' + Vectorizer.fmt(c2y) +
        ' ' + Vectorizer.fmt(x2) + ' ' + Vectorizer.fmt(y2);
    }
    d += 'Z';
    return d;
  }

  /** 主体平均色（按 alpha 加权），返回 #rrggbb */
  static averageColor(rgba: Uint8Array, alpha: Uint8Array, w: number, h: number): string {
    let r = 0;
    let g = 0;
    let b = 0;
    let cnt = 0;
    for (let i = 0; i < alpha.length; i++) {
      if (alpha[i] > 128) {
        const j = i * 4;
        r += rgba[j];
        g += rgba[j + 1];
        b += rgba[j + 2];
        cnt++;
      }
    }
    if (cnt === 0) {
      return '#808080';
    }
    return '#' + Vectorizer.hexByte(Math.round(r / cnt)) +
      Vectorizer.hexByte(Math.round(g / cnt)) +
      Vectorizer.hexByte(Math.round(b / cnt));
  }

  private static hexByte(v: number): string {
    if (v < 0) {
      v = 0;
    } else if (v > 255) {
      v = 255;
    }
    const s = v.toString(16);
    return s.length === 1 ? '0' + s : s;
  }

  /** 坐标格式化：保留 1 位小数 */
  private static fmt(v: number): string {
    let r = Math.round(v * 10) / 10;
    if (r === 0) {
      r = 0;
    }
    return r.toString();
  }
}
