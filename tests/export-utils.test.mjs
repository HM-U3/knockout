// Run with Node 24+: node --test tests/export-utils.test.mjs
// Execute the actual ArkTS algorithm bodies; no duplicate implementation under test.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';

const sourceRoot = new URL('../entry/src/main/ets/utils/', import.meta.url);
function source(name) {
  return stripTypeScriptTypes(readFileSync(new URL(name, sourceRoot), 'utf8')
    .replace(/^import .*;\n/gm, '')
    .replace(/export /g, ''), { mode: 'transform' });
}
const Vectorizer = new Function(source('Vectorizer.ets') + '; return Vectorizer;')();
const fileBody = source('FileUtil.ets') + '; return { FileUtil, SaveOutcome };';

function contains(loop, x, y) {
  let inside = false;
  for (let i = 0, j = loop.length - 2; i < loop.length; j = i, i += 2) {
    const xi = loop[i], yi = loop[i + 1], xj = loop[j], yj = loop[j + 1];
    if ((yi > y) !== (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi) inside = !inside;
  }
  return inside;
}
function filled(loops, x, y) {
  return loops.reduce((inside, loop) => inside !== contains(loop, x, y), false);
}

test('fully opaque image retains its outer contour instead of exporting an empty path', () => {
  const mask = new Uint8Array(16).fill(255);
  const loops = Vectorizer.traceContours(mask, 4, 4, 128);
  assert.equal(loops.length, 1);
  assert(filled(loops, 0.5, 0.5));
  assert(filled(loops, 3.5, 3.5));
  assert(!filled(loops, 4.5, 2));
  assert.match(Vectorizer.buildPathData(mask, 4, 4, 128, 1.5, false), /^M.*Z$/);
});

test('edge-touching subject closes at the canvas edge and does not fill its background', () => {
  const mask = new Uint8Array([255, 255, 0, 255, 255, 0, 0, 0, 0]);
  const loops = Vectorizer.traceContours(mask, 3, 3, 128);
  assert.equal(loops.length, 1);
  assert(filled(loops, 0.5, 0.5));
  assert(filled(loops, 1.5, 1.5));
  assert(!filled(loops, 2.5, 1.5));
});

test('single-pixel and one-pixel-wide images remain exportable at the largest UI tolerance', () => {
  for (const [w, h] of [[1, 1], [1, 4], [4, 1]]) {
    const mask = new Uint8Array(w * h).fill(255);
    assert.equal(Vectorizer.traceContours(mask, w, h, 128).length, 1);
    assert.match(Vectorizer.buildPathData(mask, w, h, 128, 4, false), /^M.*Z$/);
  }
});

test('an interior hole and separate island preserve even-odd topology', () => {
  const mask = new Uint8Array(81).fill(255);
  for (let y = 2; y <= 6; y++) for (let x = 2; x <= 6; x++) mask[y * 9 + x] = 0;
  mask[4 * 9 + 4] = 255;
  const loops = Vectorizer.traceContours(mask, 9, 9, 128);
  assert.equal(loops.length, 3);
  assert(filled(loops, 0.5, 4.5));
  assert(!filled(loops, 2.5, 4.5));
  assert(filled(loops, 4.5, 4.5));
});

test('transparent and malformed masks produce no path', () => {
  assert.deepEqual(Vectorizer.traceContours(new Uint8Array(16), 4, 4, 128), []);
  assert.deepEqual(Vectorizer.traceContours(new Uint8Array(1), 4, 4, 128), []);
  assert.deepEqual(Vectorizer.traceContours(new Uint8Array(1), 1, 1, NaN), []);
});

function mockedFileUtil({ uris = ['test://export'], write, closeError, pickerError } = {}) {
  const calls = { opens: 0, closes: 0, chunks: [] };
  const fileIo = {
    OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
    async open() { calls.opens++; return { fd: 12 }; },
    writeSync(fd, buffer, options) {
      assert.equal(fd, 12);
      calls.chunks.push({ bytes: [...new Uint8Array(buffer)], offset: options.offset });
      return write ? write(buffer, options) : buffer.byteLength;
    },
    closeSync() { calls.closes++; if (closeError) throw new Error('close failed'); }
  };
  const picker = {
    DocumentSaveOptions: class {},
    DocumentViewPicker: class { async save() { if (pickerError) throw new Error('picker failed'); return uris; } }
  };
  return { ...new Function('fileIo', 'picker', fileBody)(fileIo, picker), calls };
}

test('cancel does not open a file and is distinct from a failure', async () => {
  const mock = mockedFileUtil({ uris: [] });
  assert.equal(await mock.FileUtil.saveData('x.png', new ArrayBuffer(4)), mock.SaveOutcome.CANCELLED);
  assert.equal(mock.calls.opens, 0);
  assert.equal(mock.calls.closes, 0);
});

test('short writes continue from the unwritten bytes and close once', async () => {
  const mock = mockedFileUtil({ write: (buffer) => Math.min(2, buffer.byteLength) });
  assert.equal(await mock.FileUtil.saveData('x.png', new Uint8Array([1, 2, 3, 4, 5]).buffer), mock.SaveOutcome.SAVED);
  assert.deepEqual(mock.calls.chunks, [
    { bytes: [1, 2, 3, 4, 5], offset: 0 },
    { bytes: [3, 4, 5], offset: 2 },
    { bytes: [5], offset: 4 }
  ]);
  assert.equal(mock.calls.closes, 1);
});

test('write failure closes the descriptor and never reports a successful export', async () => {
  const mock = mockedFileUtil({ write: () => { throw new Error('disk full'); } });
  assert.equal(await mock.FileUtil.saveData('x.png', new ArrayBuffer(4)), mock.SaveOutcome.FAILED);
  assert.equal(mock.calls.closes, 1);
});

test('zero write and close failure are both reported as failure', async () => {
  const zero = mockedFileUtil({ write: () => 0 });
  assert.equal(await zero.FileUtil.saveData('x.png', new ArrayBuffer(4)), zero.SaveOutcome.FAILED);
  assert.equal(zero.calls.closes, 1);
  const close = mockedFileUtil({ closeError: true });
  assert.equal(await close.FileUtil.saveData('x.png', new ArrayBuffer(4)), close.SaveOutcome.FAILED);
});
