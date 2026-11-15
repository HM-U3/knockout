/* Runs the actual platform-independent .ets mask engine in Node; no UI/SDK behavior is mocked. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
let ts;
for (const candidate of [process.env.TYPESCRIPT_PATH, 'typescript',
  '/Applications/DevEco-Studio.app/Contents/tools/arktsdoc/node_modules/typescript']) {
  if (!candidate) continue;
  try { ts = require(candidate); break; } catch {}
}
if (!ts) throw new Error('Install TypeScript or set TYPESCRIPT_PATH to the TypeScript module.');
const sourceRoot = path.resolve(__dirname, '../entry/src/main/ets');
const cache = new Map();
function loadEts(filename) {
  const full = path.resolve(filename);
  if (cache.has(full)) return cache.get(full);
  const compiled = ts.transpileModule(fs.readFileSync(full, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
    fileName: full.replace(/\.ets$/, '.ts'),
    reportDiagnostics: true
  });
  assert.equal((compiled.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error).length, 0);
  const mod = { exports: {} };
  const factory = vm.runInThisContext('(function(require,module,exports){' + compiled.outputText + '\n})', { filename: full });
  factory(name => loadEts(path.resolve(path.dirname(full), name + '.ets')), mod, mod.exports);
  cache.set(full, mod.exports);
  return mod.exports;
}
const { MaskEngine, StrokeOp } = loadEts(path.join(sourceRoot, 'utils/MaskEngine.ets'));
const ERASE = 0, RESTORE = 1;
let count = 0;
function test(name, run) {
  run(); count++; console.log('PASS ' + name);
}
function make(w = 5, h = 5, alpha = 255, source) {
  const engine = new MaskEngine();
  engine.init(w, h, new Uint8Array(w * h).fill(alpha), source);
  return engine;
}
function mask(engine) { return Array.from(engine.currentAlpha()); }

test('single point stamps exactly one disk and undo/redo are reversible', () => {
  const engine = make();
  const original = mask(engine);
  assert.equal(engine.beginStroke(ERASE, 0.5, 2.5, 2.5), true);
  assert.equal(engine.alphaRef()[12], 0);
  assert.equal(engine.opCount, 0);
  assert.equal(engine.commitStroke(), true);
  assert.equal(mask(engine).filter(a => a === 0).length, 1);
  assert.equal(engine.opCount, 1);
  const edited = mask(engine);
  assert.equal(engine.undo(), true);
  assert.deepEqual(mask(engine), original);
  assert.equal(engine.redo(), true);
  assert.deepEqual(mask(engine), edited);
});

test('continuous stroke includes endpoint and commits one history step', () => {
  const engine = make(7, 3);
  engine.beginStroke(ERASE, 0.5, 1.5, 1.5);
  engine.extendStroke(5.5, 1.5);
  engine.commitStroke();
  assert.deepEqual(mask(engine).slice(7, 14), [255, 0, 0, 0, 0, 0, 255]);
  assert.equal(engine.opCount, 1);
  engine.undo();
  assert.ok(mask(engine).every(a => a === 255));
});

test('cancel rolls back live alpha and preserves prior history', () => {
  const engine = make();
  engine.push(new StrokeOp(ERASE, 0.5, [0.5, 0.5]));
  const prior = mask(engine);
  engine.beginStroke(ERASE, 1.2, 2.5, 2.5);
  engine.extendStroke(4.5, 4.5);
  assert.notDeepEqual(mask(engine), prior);
  assert.equal(engine.cancelStroke(), true);
  assert.deepEqual(mask(engine), prior);
  assert.equal(engine.opCount, 1);
  assert.equal(engine.cancelStroke(), false);
});

test('restore recovers AI-erased pixels using original alpha', () => {
  const source = new Uint8Array(9).fill(255);
  source[4] = 128;
  const engine = make(3, 3, 0, source);
  engine.beginStroke(RESTORE, 0.5, 1.5, 1.5);
  engine.commitStroke();
  assert.equal(engine.alphaRef()[4], 128);
  assert.equal(mask(engine).filter(a => a !== 0).length, 1);
  engine.undo(); assert.equal(engine.alphaRef()[4], 0);
  engine.redo(); assert.equal(engine.alphaRef()[4], 128);
});

test('source transparency caps AI alpha and survives reset', () => {
  const source = new Uint8Array([0, 90, 200, 255]);
  const engine = make(2, 2, 255, source);
  assert.deepEqual(mask(engine), [0, 90, 200, 255]);
  engine.push(new StrokeOp(ERASE, 3, [1, 1]));
  engine.reset();
  assert.deepEqual(mask(engine), [0, 90, 200, 255]);
});

test('multi-step history restores the correct states in both directions', () => {
  const engine = make();
  const states = [mask(engine)];
  for (const [x, y] of [[0.5, 0.5], [2.5, 2.5], [4.5, 4.5]]) {
    engine.push(new StrokeOp(ERASE, 0.5, [x, y]));
    states.push(mask(engine));
  }
  for (let i = 2; i >= 0; i--) { assert.equal(engine.undo(), true); assert.deepEqual(mask(engine), states[i]); }
  assert.equal(engine.undo(), false);
  for (let i = 1; i <= 3; i++) { assert.equal(engine.redo(), true); assert.deepEqual(mask(engine), states[i]); }
  assert.equal(engine.redo(), false);
});

test('new meaningful edit clears redo; empty and cancelled strokes do not', () => {
  const engine = make(3, 3, 0, new Uint8Array(9).fill(255));
  engine.push(new StrokeOp(RESTORE, 0.5, [0.5, 0.5]));
  engine.undo();
  assert.equal(engine.canRedo(), true);
  engine.beginStroke(ERASE, 0.5, 2.5, 2.5);
  assert.equal(engine.commitStroke(), false);
  assert.equal(engine.canRedo(), true);
  engine.beginStroke(RESTORE, 0.5, 2.5, 2.5);
  engine.cancelStroke();
  assert.equal(engine.canRedo(), true);
  engine.beginStroke(RESTORE, 0.5, 1.5, 1.5);
  engine.commitStroke();
  assert.equal(engine.canRedo(), false);
});

test('undo during a live stroke cancels that stroke then undoes history', () => {
  const engine = make();
  engine.push(new StrokeOp(ERASE, 0.5, [0.5, 0.5]));
  engine.beginStroke(ERASE, 1, 3.5, 3.5);
  assert.equal(engine.undo(), true);
  assert.ok(mask(engine).every(a => a === 255));
  assert.equal(engine.commitStroke(), false);
});

test('history and returned snapshots do not alias callers arrays', () => {
  const initial = new Uint8Array(9).fill(255);
  const engine = new MaskEngine(); engine.init(3, 3, initial);
  initial.fill(0);
  const points = [1.5, 1.5];
  const op = new StrokeOp(ERASE, 0.5, points);
  engine.push(op);
  points[0] = 100;
  op.points[0] = 100;
  const snapshot = engine.opsSnapshot(); snapshot[0].points[1] = 100;
  engine.currentAlpha().fill(123);
  engine.undo(); engine.redo();
  assert.equal(engine.alphaRef()[4], 0);
  assert.equal(mask(engine).filter(a => a === 0).length, 1);
});

test('outside-image paths are safe and brush edges are clipped', () => {
  const engine = make();
  engine.push(new StrokeOp(ERASE, 1, [-50, -50]));
  assert.equal(engine.opCount, 0);
  engine.push(new StrokeOp(ERASE, 0.5, [-10, 0.5, 10, 0.5]));
  assert.deepEqual(mask(engine).slice(0, 5), [0, 0, 0, 0, 0]);
  assert.ok(mask(engine).slice(5).every(a => a === 255));
});

test('invalid inputs neither mutate alpha nor become history', () => {
  const engine = make(); const original = mask(engine);
  for (const op of [new StrokeOp(9, 2, [1, 1]), new StrokeOp(ERASE, NaN, [1, 1]),
    new StrokeOp(ERASE, 2, [1]), new StrokeOp(ERASE, 2, [NaN, 1]), new StrokeOp(ERASE, 0, [1, 1])]) {
    engine.push(op);
  }
  assert.deepEqual(mask(engine), original); assert.equal(engine.opCount, 0);
  assert.equal(engine.beginStroke(ERASE, 1, Infinity, 0), false);
  assert.throws(() => engine.init(0, 1, new Uint8Array(0)), RangeError);
  assert.throws(() => engine.init(2, 2, new Uint8Array(3)), RangeError);
  assert.throws(() => engine.init(2, 2, new Uint8Array(4), new Uint8Array(3)), RangeError);
  assert.throws(() => engine.applyTo(new Uint8Array(3), new StrokeOp(ERASE, 1, [0, 0])), RangeError);
});

test('reset clears live edits and both history stacks', () => {
  const engine = make();
  engine.push(new StrokeOp(ERASE, 1, [1, 1])); engine.undo();
  engine.beginStroke(ERASE, 1, 3, 3); engine.reset();
  assert.ok(mask(engine).every(a => a === 255));
  assert.equal(engine.canUndo(), false); assert.equal(engine.canRedo(), false);
  assert.equal(engine.commitStroke(), false);
});
test('square brush erases an axis-aligned square instead of a circle', () => {
  const square = make(9, 9);
  assert.equal(square.beginStroke(ERASE, 2.5, 4.5, 4.5, 1), true);
  square.commitStroke();
  const s = mask(square);
  assert.equal(s[2 * 9 + 2], 0, 'square brush must reach the corner pixel');
  assert.equal(s[2 * 9 + 4], 0);
  assert.equal(s[1 * 9 + 1], 255, 'square brush must stay inside |dx|,|dy| <= r');

  const round = make(9, 9);
  round.beginStroke(ERASE, 2.5, 4.5, 4.5, 0);
  round.commitStroke();
  const c = mask(round);
  assert.equal(c[2 * 9 + 2], 255, 'circle brush must not reach the corner pixel');
  assert.equal(c[2 * 9 + 4], 0);

  const erased = (a) => a.filter((v) => v === 0).length;
  assert.equal(erased(s), 25, 'square covers 5x5 pixels');
  assert.equal(erased(c), 21, 'circle covers 21 pixels of the same 5x5 box');

  // 形状记进历史：撤销能还原，重做仍是方形
  const e2 = make(9, 9);
  e2.beginStroke(ERASE, 2.5, 4.5, 4.5, 1); e2.commitStroke();
  assert.equal(e2.undo(), true);
  assert.equal(mask(e2)[2 * 9 + 2], 255);
  assert.equal(e2.redo(), true);
  assert.equal(mask(e2)[2 * 9 + 2], 0);
});

test('smallest brush (radius 0.5 = 1px diameter) erases a single pixel', () => {
  const engine = make(5, 5);
  assert.equal(engine.beginStroke(ERASE, 0.5, 2.5, 2.5, 0), true);
  engine.commitStroke();
  assert.equal(mask(engine).filter((v) => v === 0).length, 1);
  // 方形 1px 笔刷同样只擦一个像素（切比雪夫距离不会把角上多擦一圈）
  const square = make(5, 5);
  square.beginStroke(ERASE, 0.5, 2.5, 2.5, 1);
  square.commitStroke();
  assert.equal(mask(square).filter((v) => v === 0).length, 1);

  // 半径 1（直径 2px）：圆是十字 5 像素，方形是 3x3 共 9 像素
  const round2 = make(5, 5);
  round2.beginStroke(ERASE, 1, 2.5, 2.5, 0);
  round2.commitStroke();
  assert.equal(mask(round2).filter((v) => v === 0).length, 5);
  const square2 = make(5, 5);
  square2.beginStroke(ERASE, 1, 2.5, 2.5, 1);
  square2.commitStroke();
  assert.equal(mask(square2).filter((v) => v === 0).length, 9);
});

console.log(`${count} mask-engine regression tests passed.`);
