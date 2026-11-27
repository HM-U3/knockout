/* Tests actual EditorPage input/state methods and PixelComposer without claiming native Canvas validation. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
let ts;
for (const candidate of [process.env.TYPESCRIPT_PATH, 'typescript', '/Applications/DevEco-Studio.app/Contents/tools/arktsdoc/node_modules/typescript']) {
  if (!candidate) continue;
  try { ts = require(candidate); break; } catch {}
}
if (!ts) throw new Error('Install TypeScript or set TYPESCRIPT_PATH.');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const modules = new Map();
function loadEts(file) {
  file = path.resolve(file);
  if (modules.has(file)) return modules.get(file);
  const code = ts.transpileModule(fs.readFileSync(file, 'utf8'), {compilerOptions: {module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020}, fileName: file.replace(/\.ets$/, '.ts')}).outputText;
  const mod = { exports: {} };
  vm.runInThisContext('(function(require,module,exports){'+code+'\n})', {filename: file})(name => loadEts(path.resolve(path.dirname(file), name+'.ets')), mod, mod.exports);
  modules.set(file, mod.exports); return mod.exports;
}
const { MaskEngine } = loadEts(path.join(root, 'utils/MaskEngine.ets'));
const { PixelComposer } = loadEts(path.join(root, 'utils/PixelComposer.ets'));
const constants = loadEts(path.join(root, 'common/Constants.ets'));
class FakeCanvas {
  width = 400; height = 600; draws = [];
  clearRect() {} fillRect() {} beginPath() {} roundRect() {} arc() {} clip() {} save() {} restore() {} stroke() {}
  drawImage(...args) { this.draws.push(args); }
}
class FakePixelMap {
  constructor(data, options) { this.data = new Uint8Array(data.slice(0)); this.options = options; this.released = false; }
  writeBufferToPixelsSync(data) { assert.equal(this.released, false); this.data.set(new Uint8Array(data)); }
  // 兼容旧命名（API 26 写法），便于对照测试
  writeAllPixelsFromBufferSync(data) { return this.writeBufferToPixelsSync(data); }
  release() { this.released = true; return Promise.resolve(); }
}
let source = fs.readFileSync(path.join(root, 'pages/EditorPage.ets'), 'utf8');
source = source.slice(0, source.indexOf('  build() {')) + '\n}';
/**
 * ArkUI 的声明式容器写法（`Column() { ... } .width()`）本来就不是合法 TS，
 * 以前是靠 `}` 收尾时的错误恢复「碰巧」没报错 —— 多加一个 @Builder 就会失衡。
 * 这个用例校验的是画布/笔画/文字这些纯逻辑，所以把 @Builder 方法整段剔掉再编译：
 * 既保留类型检查的意义，又不会因为新增 UI 而假报错。
 */
function stripBuilders(src) {
  const lines = src.split('\n');
  const out = [];
  for (let i = 0; i < lines.length; i++) {
    if (/^\s*@Builder\s*$/.test(lines[i])) {
      let depth = 0, started = false, j = i + 1;
      for (; j < lines.length; j++) {
        for (const ch of lines[j]) {
          if (ch === '{') { depth++; started = true; }
          else if (ch === '}') { depth--; }
        }
        if (started && depth === 0) break;
      }
      i = j;
      continue;
    }
    out.push(lines[i]);
  }
  return out.join('\n');
}
source = stripBuilders(source);
source = source.replace(/^import .*;\r?\n/gm, '').replace(/^@Entry\r?\n|^@Component\r?\n/gm, '').replace(/@State\s+/g, '').replace(/@StorageLink\('[^']+'\)\s*/g, '').replace('struct EditorPage', 'class EditorPage');
source += '\n globalThis.EditorForTest = EditorPage;';
const compiled = ts.transpileModule(source, {compilerOptions: {target: ts.ScriptTarget.ES2020}, reportDiagnostics: true, fileName: 'EditorTest.ts'});
assert.equal((compiled.diagnostics || []).filter(d => d.category === ts.DiagnosticCategory.Error).length, 0);
const context = { MaskEngine, PixelComposer, ...constants,
  uiMaterial: { isImmersiveMaterialSupported: () => false },
  CanvasRenderingContext2D: FakeCanvas, RenderingContextSettings: class {}, LengthMetricsUnit: { DEFAULT: 0 },
  image: { AlphaType: { PREMUL: 2, UNPREMUL: 3, OPAQUE: 1 }, PixelMapFormat: { RGBA_8888: 3 },
    createPixelMapSync: (data, options) => new FakePixelMap(data, options),
    createPixelMapFromPixelsSync: (data, options) => new FakePixelMap(data, options) },
  TouchType: { Down: 0, Up: 1, Move: 2, Cancel: 3 },
  SaveOutcome: { SAVED: 0, CANCELLED: 1, FAILED: 2 },
  $r: s => s, console, Uint8Array, ArrayBuffer, Map
};
vm.createContext(context); vm.runInContext(compiled.outputText, context);
const Editor = context.EditorForTest, T = context.TouchType;
let count = 0;
function test(name, run) { run(); count++; console.log('PASS ' + name); }
function touch(id, x, y, local) { return { id, x, y, getCurrentLocalPosition: local ? () => local : undefined }; }
function event(type, touches, changedTouches) { return { type, touches, changedTouches }; }
function editor(w=8,h=8) {
  const e = new Editor();
  e.hasImage = true; e.canvasReady = true; e.imgW=w; e.imgH=h; e.areaW=400; e.areaH=600;
  e.viewS=1; e.fitS=1; e.viewOx=0; e.viewOy=0; e.brush=.5;
  e.sourceRGBA=new Uint8Array(w*h*4).fill(255); e.previewBuffer=new ArrayBuffer(w*h*4); e.previewBytes=new Uint8Array(e.previewBuffer); e.previewBytes.set(e.sourceRGBA);
  e.engine.init(w,h,new Uint8Array(w*h).fill(255)); e.replayAll();
  return e;
}
function mask(e) { return Array.from(e.engine.currentAlpha()); }

test('DOWN then UP alone preserves the final segment and one undo step', () => {
  const e=editor();
  e.onCanvasTouch(event(T.Down,[touch(7,.5,1.5)],[touch(7,.5,1.5)]));
  e.onCanvasTouch(event(T.Up,[],[touch(7,6.5,1.5)]));
  assert.deepEqual(mask(e).slice(8,16),[0,0,0,0,0,0,0,255]);
  assert.equal(e.opCount,1); assert.equal(e.canUndo,true);
  e.onUndo(); assert.ok(mask(e).every(a=>a===255)); assert.equal(e.canRedo,true);
  e.onRedo(); assert.equal(e.previewPm.data[(8+6)*4+3],0);
});

test('CANCEL discards the live stroke, preview and history agree', () => {
  const e=editor();
  e.onCanvasTouch(event(T.Down,[touch(1,2.5,2.5)],[touch(1,2.5,2.5)]));
  assert.equal(e.engine.alphaRef()[18],0);
  e.onCanvasTouch(event(T.Cancel,[],[touch(1,2.5,2.5)]));
  assert.ok(mask(e).every(a=>a===255)); assert.equal(e.opCount,0);
  assert.equal(e.previewPm.data[18*4+3],255); assert.equal(e.touches.size,0);
});

test('second finger DOWN cancels paint before any MOVE and pinch tail never paints', () => {
  const e=editor();
  e.onCanvasTouch(event(T.Down,[touch(1,2.5,2.5)],[touch(1,2.5,2.5)]));
  e.onCanvasTouch(event(T.Down,[touch(1,2.5,2.5),touch(2,6.5,2.5)],[touch(2,6.5,2.5)]));
  assert.equal(e.strokeActive,false); assert.ok(mask(e).every(a=>a===255));
  e.onCanvasTouch(event(T.Up,[touch(1,2.5,2.5)],[touch(2,6.5,2.5)]));
  e.onCanvasTouch(event(T.Move,[touch(1,4.5,2.5)],[touch(1,4.5,2.5)]));
  e.onCanvasTouch(event(T.Up,[],[touch(1,4.5,2.5)]));
  assert.equal(e.opCount,0); assert.ok(mask(e).every(a=>a===255));
});

test('touch x/y are component-local coordinates and drive painting', () => {
  // 重定向到 API 24 后不再使用 getCurrentLocalPosition()，直接取 TouchObject.x / y
  // （ArkUI 中该坐标本就相对当前组件布局）。这里验证 stale global 位置不参与绘制。
  const e=editor(); const point=touch(1,3.5,4.5);
  e.onCanvasTouch(event(T.Down,[point],[point])); e.onCanvasTouch(event(T.Up,[],[point]));
  assert.equal(e.engine.alphaRef()[4*8+3],0); assert.equal(mask(e).filter(a=>a===0).length,1);
});

test('busy and original-image comparison prevent editing', () => {
  const e=editor(); e.busy=true;
  e.onCanvasTouch(event(T.Down,[touch(1,1,1)],[touch(1,1,1)]));
  e.busy=false; e.compare=true;
  e.onCanvasTouch(event(T.Down,[touch(1,1,1)],[touch(1,1,1)]));
  assert.ok(mask(e).every(a=>a===255)); assert.equal(e.strokeActive,false);
});

test('image-space painting is independent of view scale and offset', () => {
  const e=editor(); e.viewS=4; e.viewOx=30; e.viewOy=50;
  const p=touch(1,30+2.5*4,50+3.5*4);
  e.onCanvasTouch(event(T.Down,[p],[p])); e.onCanvasTouch(event(T.Up,[],[p]));
  assert.equal(e.engine.alphaRef()[3*8+2],0); assert.equal(mask(e).filter(a=>a===0).length,1);
});

test('two-finger pan moves both axes even when the image is smaller than the viewport', () => {
  // 8x8 图像在 400x600 视口里：两个方向都比视口小，历史实现会强制居中 → 左右拖不动
  const e=editor(); e.viewOx=100; e.viewOy=100;
  const a=touch(1,100,100), b=touch(2,200,100);
  e.onCanvasTouch(event(T.Down,[a,b],[a]));
  e.onCanvasTouch(event(T.Down,[a,b],[b]));
  const a2=touch(1,130,105), b2=touch(2,230,105);
  e.onCanvasTouch(event(T.Move,[a2,b2],[a2,b2]));
  assert.equal(Math.round(e.viewOx),130);
  assert.equal(Math.round(e.viewOy),105);
  assert.equal(e.viewS,1); // 间距不变，缩放不得漂移
});

test('pan is still bounded so the image cannot leave the viewport', () => {
  const e=editor(); e.viewOx=100; e.viewOy=100;
  e.clampView.call(e);
  e.viewOx=-500; e.viewOy=99999; e.clampView.call(e);
  assert.equal(e.viewOx,0);        // 左移最远贴左边界
  assert.equal(e.viewOy,600-8);    // 下移最远贴下边界
});

test('loupe center stays fixed at image corner with checkerboard outside', () => {
  const rgba=new Uint8Array(3*3*4); const alpha=new Uint8Array(9).fill(255);
  for(let i=0;i<9;i++) rgba.set([150+i,20,30,255],i*4);
  const buf=new Uint8Array(PixelComposer.loupe(rgba,alpha,3,3,.5,.5,5,5));
  const center=(2*5+2)*4;
  assert.equal(buf[center],150); assert.equal(buf[0],0x2E);
  assert.equal(buf[(2*5+3)*4],151);
});

test('loupe samples live alpha and blends soft edges correctly', () => {
  const rgba=new Uint8Array([200,100,50,255]); const alpha=new Uint8Array([128]);
  const buf=new Uint8Array(PixelComposer.loupe(rgba,alpha,1,1,.5,.5,1,1));
  assert.equal(buf[0],Math.round(200*128/255+0x2E*(1-128/255)));
  alpha[0]=0;
  assert.deepEqual(Array.from(new Uint8Array(PixelComposer.loupe(rgba,alpha,1,1,.5,.5,1,1))),[0x2E,0x3B,0x35,255]);
});

test('premultiplied source is normalized once without corrupting input', () => {
  const source=new Uint8Array([100,50,25,128,20,30,40,255]);
  assert.deepEqual(Array.from(PixelComposer.straightRGBA(source,true)),[199,100,50,128,20,30,40,255]);
  assert.equal(source[0],100);
});
console.log(`${count} editor/compositor regression tests passed.`);
