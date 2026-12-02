/* 文字外接框 / 命中检测 / 颜色换算的纯逻辑回归测试（不涉及 Canvas）。 */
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
const { TextLayout } = loadEts(path.join(root, 'utils/TextLayout.ets'));
const { TextItem } = loadEts(path.join(root, 'common/Constants.ets'));

let count = 0;
function test(name, fn) { fn(); count++; console.log('  ok  ' + name); }

test('中文按一个字号宽、英文按 0.55 字号估算', () => {
  assert.equal(TextLayout.estimateWidth('中文', 100), 200);
  assert.ok(Math.abs(TextLayout.estimateWidth('ab', 100) - 110) < 1e-6);
  // 空文本也给一点点宽度，避免外接框退化成 0
  assert.equal(TextLayout.estimateWidth('', 100), 50);
});

test('外接框：未渲染过用估算 + 内边距，渲染过用缓存', () => {
  const item = new TextItem('AB', 100, '#FFFFFF', 0, 0);
  assert.equal(item.boxW, 0);
  // 110 估算 + 4? 内边距 max(4, 100*0.18)=18 → 110 + 36
  assert.equal(TextLayout.boxW(item), 110 + 36);
  assert.equal(TextLayout.boxH(item), 135);
  item.boxW = 200;
  item.boxH = 140;
  assert.equal(TextLayout.boxW(item), 200);
  assert.equal(TextLayout.boxH(item), 140);
});

test('命中：中心命中、就近容差命中、远处不命中', () => {
  const items = [new TextItem('Hello', 100, '#FFFFFF', 500, 500)];
  assert.equal(TextLayout.hitTest(items, 500, 500, 0), 0);
  const halfW = TextLayout.boxW(items[0]) / 2;
  assert.equal(TextLayout.hitTest(items, 500 + halfW - 1, 500, 0), 0);
  assert.equal(TextLayout.hitTest(items, 500 + halfW + 50, 500, 0), -1);
  // 手指容差把边界外扩后又能命中
  assert.equal(TextLayout.hitTest(items, 500 + halfW + 20, 500, 30), 0);
});

test('重叠文字取后添加的那条（上层优先）', () => {
  const items = [
    new TextItem('底', 100, '#FFFFFF', 300, 300),
    new TextItem('顶', 100, '#FFFFFF', 300, 300)
  ];
  assert.equal(TextLayout.hitTest(items, 300, 300, 0), 1);
});

test('空列表不命中', () => {
  assert.equal(TextLayout.hitTest([], 10, 10, 20), -1);
});

test('#RGB 与 #RRGGBB 都能解析，坏值退回白色', () => {
  assert.deepEqual(TextLayout.hexToRgb('#F00'), [255, 0, 0]);
  assert.deepEqual(TextLayout.hexToRgb('32ADE6'), [50, 173, 230]);
  assert.deepEqual(TextLayout.hexToRgb('nope'), [255, 255, 255]);
});

test('rgbToHsv：纯红 / 纯白 / 纯黑 / 中灰', () => {
  const red = TextLayout.rgbToHsv('#FF0000');
  assert.deepEqual([Math.round(red[0]), Math.round(red[1]), Math.round(red[2])], [0, 1, 1]);
  const white = TextLayout.rgbToHsv('#FFFFFF');
  assert.deepEqual([Math.round(white[0]), Math.round(white[1]), Math.round(white[2])], [0, 0, 1]);
  const black = TextLayout.rgbToHsv('#000000');
  assert.equal(Math.round(black[2]), 0);
  const blue = TextLayout.rgbToHsv('#0000FF');
  assert.deepEqual([Math.round(blue[0]), Math.round(blue[1]), Math.round(blue[2])], [240, 1, 1]);
});

test('底色改动只影响那一条，外接框口径不变', () => {
  const item = new TextItem('底色', 60, '#FFFFFF', 100, 200, '#FFCC00');
  assert.equal(item.bg, '#FFCC00');
  const before = TextLayout.boxW(item);
  item.bg = '';
  assert.equal(TextLayout.boxW(item), before, '清掉底色不会改变文字外接框');
  assert.equal(item.color, '#FFFFFF', '底色与文字色互不影响');
});

test('拖动限位：图内不夹、越界夹回、整块文字不出界', () => {
  // 100x50 的文字放进 1000x800 的图，中心在合法范围内不动
  assert.deepEqual(TextLayout.clampCenter(500, 400, 100, 50, 1000, 800), [500, 400]);
  // 往左上角拖过界：中心最多到半宽/半高
  assert.deepEqual(TextLayout.clampCenter(-300, -300, 100, 50, 1000, 800), [50, 25]);
  // 往右下角拖过界
  assert.deepEqual(TextLayout.clampCenter(2000, 2000, 100, 50, 1000, 800), [950, 775]);
  // 文字比图还大：中心可在整个图范围内自由移动，不再锁死在正中
  assert.deepEqual(TextLayout.clampCenter(999, 999, 3000, 3000, 1000, 800), [999, 800]);
  assert.deepEqual(TextLayout.clampCenter(-50, -50, 3000, 3000, 1000, 800), [0, 0]);
  // 只有水平方向超宽：X 自由、Y 仍按整块文字不出界
  assert.deepEqual(TextLayout.clampCenter(300, 300, 2000, 100, 1000, 800), [300, 300]);
  assert.deepEqual(TextLayout.clampCenter(300, 900, 2000, 100, 1000, 800), [300, 750]);
});

test('默认字号：大图取上限 300，小图按一行 6 字收敛', () => {
  // 12MP 大图（4000×3000）保持 300
  assert.equal(TextLayout.defaultSize(4000, 3000, 300, 12, 6), 300);
  // 1440×960 截图：1440*0.9/6 = 216，6 个字约 1300px，放得下也拖得动
  assert.equal(TextLayout.defaultSize(1440, 960, 300, 12, 6), 216);
  // 竖图（1080×1920）：按宽收
  assert.equal(TextLayout.defaultSize(1080, 1920, 300, 12, 6), 162);
  // 极小图不会低于下限
  assert.equal(TextLayout.defaultSize(40, 40, 300, 12, 6), 12);
  // 未加载图片时退回上限
  assert.equal(TextLayout.defaultSize(0, 0, 300, 12, 6), 300);
});

test('底色 / 字色对比：同色会换成黑或白，够清楚不动', () => {
  assert.equal(TextLayout.contrastOn('#FFFFFF', '#FFFFFF'), '#000000');
  assert.equal(TextLayout.contrastOn('#000000', '#000000'), '#FFFFFF');
  assert.equal(TextLayout.contrastOn('#FFFFFF', '#000000'), '');
  assert.equal(TextLayout.contrastOn('#000000', '#FFFFFF'), '');
  // 深蓝底 + 白字本来就清楚，不该被改
  assert.equal(TextLayout.contrastOn('#0A84FF', '#FFFFFF'), '');
});

console.log(`${count} text-layout tests passed.`);
