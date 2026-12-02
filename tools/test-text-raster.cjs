/* TextRaster.align 的纯逻辑回归测试（不涉及 Canvas）。
 * 重点盯住「导出后文字碎成横条纹」那类行跨度错位：
 * 只要结果里第 y 行的像素不是来自源数据第 y 行，文字就会被纵向压扁。 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
let ts;
for (const candidate of [process.env.TYPESCRIPT_PATH, 'typescript']) {
  if (!candidate) continue;
  try { ts = require(candidate); break; } catch {}
}
if (!ts) throw new Error('Install TypeScript or set TYPESCRIPT_PATH.');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const modules = new Map();
function loadEts(file) {
  file = path.resolve(file);
  if (modules.has(file)) return modules.get(file);
  const code = ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
    fileName: file.replace(/\.ets$/, '.ts')
  }).outputText;
  const mod = { exports: {} };
  vm.runInThisContext('(function(require,module,exports){' + code + '\n})', { filename: file })(
    name => loadEts(path.resolve(path.dirname(file), name + '.ets')), mod, mod.exports);
  modules.set(file, mod.exports);
  return mod.exports;
}
const { TextRaster } = loadEts(path.join(root, 'utils/TextRaster.ets'));

/** 造一块可辨认的像素：R=x, G=y, B=(x+y)&255, A=255，错位一眼能看出来 */
function makeBuffer(w, h) {
  const buf = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4;
      buf[i] = x & 255;
      buf[i + 1] = y & 255;
      buf[i + 2] = (x + y) & 255;
      buf[i + 3] = 255;
    }
  }
  return buf;
}

/** 取出像素的 (x,y) */
function px(buf, w, x, y) {
  const i = (y * w + x) * 4;
  return { r: buf[i], g: buf[i + 1], b: buf[i + 2], a: buf[i + 3] };
}

let count = 0;
function test(name, fn) { fn(); count++; console.log('  ok  ' + name); }

test('尺寸完全一致：原样返回，逐行对齐', () => {
  const src = makeBuffer(10, 4);
  const out = TextRaster.align(src, 10, 4, 10, 4);
  assert.ok(out instanceof Uint8Array);
  assert.equal(out.length, 10 * 4 * 4);
  for (let y = 0; y < 4; y++) {
    for (let x = 0; x < 10; x++) {
      assert.deepEqual(px(out, 10, x, y), px(src, 10, x, y));
    }
  }
});

test('多读到右下角（vp 当像素用，2.2 倍）：裁左上角，行号不串', () => {
  // 真实场景：声明 10×4，设备按密度返回 22×9，内容 1:1 落在左上角
  const src = makeBuffer(22, 9);
  const out = TextRaster.align(src, 22, 9, 10, 4);
  assert.ok(out instanceof Uint8Array);
  for (let y = 0; y < 4; y++) {
    for (let x = 0; x < 10; x++) {
      assert.deepEqual(px(out, 10, x, y), px(src, 22, x, y));
    }
  }
});

test('整 2 倍超采样：裁左上角后仍与源同坐标', () => {
  const src = makeBuffer(20, 8);
  const out = TextRaster.align(src, 20, 8, 10, 4);
  assert.equal(out.length, 160);
  assert.deepEqual(px(out, 10, 9, 3), px(src, 20, 9, 3));
});

test('返回区域比声明小：最近邻放大，四角与源对应', () => {
  const src = makeBuffer(5, 2);
  const out = TextRaster.align(src, 5, 2, 10, 4);
  assert.equal(out.length, 160);
  assert.deepEqual(px(out, 10, 0, 0), px(src, 5, 0, 0));
  assert.deepEqual(px(out, 10, 9, 3), px(src, 5, 4, 1));
  // 中间不能出现空洞（全是 alpha=255）
  for (let i = 3; i < out.length; i += 4) assert.equal(out[i], 255);
});

test('宽高不可信但字节数正好：直接采用', () => {
  const src = makeBuffer(10, 4);
  const out = TextRaster.align(src, 0, 0, 10, 4);
  assert.ok(out instanceof Uint8Array);
  assert.equal(out.length, 160);
  assert.deepEqual(px(out, 10, 3, 2), px(src, 10, 3, 2));
});

test('字节数与声明对不上且宽高不可信：判为不可用（宁可丢字，不出条纹）', () => {
  // 22×9 的数据配上「没有宽高信息」= 无法确定行跨度，必须放弃
  const src = makeBuffer(22, 9);
  assert.equal(TextRaster.align(src, 0, 0, 10, 4), undefined);
  // 空数据同理
  assert.equal(TextRaster.align(new Uint8Array(0), 10, 4, 10, 4), undefined);
});

test('声明尺寸非法：直接拒绝', () => {
  const src = makeBuffer(10, 4);
  assert.equal(TextRaster.align(src, 10, 4, 0, 4), undefined);
  assert.equal(TextRaster.align(src, 10, 4, 10, -1), undefined);
});

test('回归：任何情况下输出长度严格等于 wantW*wantH*4', () => {
  const cases = [[10, 4, 10, 4], [22, 9, 10, 4], [20, 8, 10, 4], [5, 2, 10, 4], [1, 1, 7, 9]];
  for (const [sw, sh, w, h] of cases) {
    const out = TextRaster.align(makeBuffer(sw, sh), sw, sh, w, h);
    assert.ok(out instanceof Uint8Array, `${sw}x${sh} -> ${w}x${h} 不应失败`);
    assert.equal(out.length, w * h * 4, `${sw}x${sh} -> ${w}x${h} 长度错`);
  }
});

test('期望尺寸带小数（padOf = size*0.18）：取整后长度仍严格等于 w*h*4', () => {
  // 生产环境 216 号字算出 1158.76x369.76，曾因此让 patch 长度对不上、整段文字被丢掉
  const wantW = 1158.76;
  const wantH = 369.76;
  const w = Math.round(wantW);
  const h = Math.round(wantH);
  const out = TextRaster.align(makeBuffer(w, h), w, h, wantW, wantH);
  assert.ok(out instanceof Uint8Array);
  assert.equal(out.length, w * h * 4);
  assert.deepEqual(px(out, w, 5, 300), px(makeBuffer(w, h), w, 5, 300));
  // 画布实际比取整后的宽度少 1 像素：也要补齐到 w，不能少给一个字节
  const out2 = TextRaster.align(makeBuffer(w - 1, h), w - 1, h, wantW, wantH);
  assert.equal(out2.length, w * h * 4);
});

/** 造一块只有指定矩形区域有墨迹的像素（模拟文字画布） */
function makeInk(w, h, rect, alpha) {
  const buf = new Uint8Array(w * h * 4);
  for (let y = rect[1]; y <= rect[3]; y++) {
    for (let x = rect[0]; x <= rect[2]; x++) {
      const i = (y * w + x) * 4;
      buf[i] = 255; buf[i + 1] = 255; buf[i + 2] = 255; buf[i + 3] = alpha;
    }
  }
  return buf;
}

test('contentBox：紧贴墨迹的外接框（闭区间）', () => {
  const src = makeInk(40, 20, [5, 3, 30, 17], 255);
  assert.deepEqual(TextRaster.contentBox(src, 40, 20, 8), [5, 3, 30, 17]);
});

test('contentBox：全透明判空，宽高与数据不符也判空', () => {
  assert.equal(TextRaster.contentBox(new Uint8Array(40 * 20 * 4), 40, 20, 8), undefined);
  assert.equal(TextRaster.contentBox(makeInk(40, 20, [1, 1, 2, 2], 255), 41, 20, 8), undefined);
  assert.equal(TextRaster.contentBox(new Uint8Array(0), 0, 0, 8), undefined);
});

test('contentBox：低于阈值的抗锯齿边缘不计入，墨迹本身越高阈值越准', () => {
  // 主体 alpha=255，外围一圈 alpha=3 的抗锯齿（低于阈值 8，应被忽略）
  const buf = makeInk(20, 10, [4, 2, 15, 7], 255);
  for (let x = 3; x <= 16; x++) {
    const i = ((1 * 20) + x) * 4 + 3;
    buf[i] = 3;
  }
  assert.deepEqual(TextRaster.contentBox(buf, 20, 10, 8), [4, 2, 15, 7]);
  // 阈值降到 0 就会把抗锯齿也算进去（第 0 行 x=3..16 那条 alpha=3 的边也算）
  assert.deepEqual(TextRaster.contentBox(buf, 20, 10, 0), [3, 1, 16, 7]);
});

test('contentBox：导出裁切路径 —— 按外接框裁出的块尺寸和外扩都对', () => {
  // 复现 renderTextPatch 的裁切：给足画布 100x60，墨迹在 30,20-70,45
  const cw = 100;
  const ch = 60;
  const src = makeInk(cw, ch, [30, 20, 70, 45], 200);
  const box = TextRaster.contentBox(src, cw, ch, 8);
  const x0 = Math.max(0, box[0] - 1);
  const y0 = Math.max(0, box[1] - 1);
  const x1 = Math.min(cw - 1, box[2] + 1);
  const y1 = Math.min(ch - 1, box[3] + 1);
  const w = x1 - x0 + 1;
  const h = y1 - y0 + 1;
  assert.equal(w, 43);   // 41 + 2*1
  assert.equal(h, 28);   // 26 + 2*1
  // 裁剪结果：四角都在墨迹上（外扩 1px 是透明边缘，中心一定是墨迹）
  const out = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    const from = ((y + y0) * cw + x0) * 4;
    out.set(src.subarray(from, from + w * 4), y * w * 4);
  }
  assert.equal(out[(14 * w + 20) * 4 + 3], 200);
  // 外扩的那一圈是透明的
  assert.equal(out[0 * 4 + 3], 0);
});

console.log('\n' + count + ' passed');
