import assert from 'node:assert/strict';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';
import { createServer } from 'vite';

// Load the TypeScript modules and real Shaka utilities without starting a
// browser, listening on a port or invoking the player UI's load handler.
globalThis.window = globalThis;
globalThis.addEventListener = () => {};
globalThis.document = { addEventListener() {} };
const vite = await createServer({
  configFile: false,
  server: { middlewareMode: true, hmr: false, watch: null },
  optimizeDeps: { noDiscovery: true }
});
const { ShakaPlayerAdapter } = await vite.ssrLoadModule('/src/ShakaPlayerAdapter.ts');
const { BilibiliDanmaku } = await vite.ssrLoadModule('/src/bilibiliDanmaku.ts');
await vite.close();
const { default: shaka } = await import('shaka-player/dist/shaka-player.ui.js');
const { Code, Severity } = shaka.util.Error;

function umpRequest(t, { read, timeout = 0, cancel = false }) {
  t.mock.method(globalThis, 'fetch', async (_, { signal }) => {
    const body = new ReadableStream({
      start(controller) {
        signal.addEventListener('abort', () => controller.error(signal.reason));
      },
      pull: read
    });
    return new Response(body, { headers: { 'content-type': 'application/vnd.yt-ump' } });
  });
  const adapter = new ShakaPlayerAdapter();
  adapter.requestMetadataManager = { getRequestMetadata: () => ({ isSABR: true }) };
  const operation = adapter.parseRequest(
    'https://example.org/video',
    { method: 'GET', headers: {}, retryParameters: { timeout } },
    shaka.net.NetworkingEngine.RequestType.SEGMENT,
    () => {},
    () => { if (cancel) queueMicrotask(() => operation.abort()); },
    {}
  );
  return operation.promise;
}

test('UMP preserves the original network failure on a broken stream', async (t) => {
  const cause = new TypeError('disconnected');
  await assert.rejects(umpRequest(t, { read: (stream) => stream.error(cause) }),
    (error) => error.code === Code.HTTP_ERROR && error.data[1] === cause);
});

test('UMP keeps retryable protocol failures intact', async (t) => {
  await assert.rejects(umpRequest(t, { read: (stream) => stream.close() }),
    (error) => error.severity === Severity.RECOVERABLE &&
      error.data[0] === 'Empty response with no redirect information');
});

test('UMP reports user cancellation during a pending read', async (t) => {
  await assert.rejects(umpRequest(t, { cancel: true }), { code: Code.OPERATION_ABORTED });
});

test('UMP reports timeout during a pending read', async (t) => {
  await assert.rejects(umpRequest(t, { timeout: 5 }), { code: Code.TIMEOUT });
});

function danmakuFixture(t) {
  const video = Object.assign(new EventTarget(), { currentTime: 0, duration: 900, paused: true });
  const frames = new Map();
  let id = 0;
  globalThis.requestAnimationFrame = (callback) => {
    frames.set(id, callback);
    return id++;
  };
  globalThis.cancelAnimationFrame = (id) => frames.delete(id);
  const nodes = new Set();
  const panel = { querySelector: () => null, insertBefore: (node) => nodes.add(node) };
  const container = {
    append: (node) => nodes.add(node),
    querySelector: () => panel,
    getBoundingClientRect: () => ({ width: 640, height: 360 })
  };
  const context = {
    clearRect: t.mock.fn(), fillText: t.mock.fn(), strokeText() {}, setTransform() {},
    measureText: () => ({ width: 20 })
  };
  document.createElement = () => Object.assign(new EventTarget(), {
    style: {}, classList: { toggle() {} }, setAttribute() {}, getContext: () => context,
    remove() { nodes.delete(this); }
  });
  let resize;
  globalThis.ResizeObserver = class {
    constructor(callback) { resize = callback; }
    observe() {}
    disconnect() {}
  };
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url) => {
    requests.push(url);
    // One protobuf element containing the text "X" at time zero.
    return new Response(new Uint8Array([10, 3, 58, 1, 88]));
  });
  return {
    video, nodes, frames, context, requests, resize: () => resize(),
    mount: () => new BilibiliDanmaku(video, container, '/segment/')
  };
}

test('danmaku stops on pause or toggle, reflows and resumes only once', async (t) => {
  const { mount, video, frames, nodes, requests, context, resize } = danmakuFixture(t);
  const overlay = mount();
  const [, button] = nodes;
  await setImmediate();
  assert.deepEqual(requests, ['/segment/1', '/segment/2']);
  assert.equal(frames.size, 0);
  video.paused = false;
  video.dispatchEvent(new Event('play'));
  video.dispatchEvent(new Event('playing'));
  assert.equal(frames.size, 1);
  const [[id, render]] = frames;
  frames.delete(id);
  render();
  assert.equal(context.fillText.mock.callCount(), 1);
  const clears = context.clearRect.mock.callCount();
  video.paused = true;
  video.dispatchEvent(new Event('pause'));
  assert.equal(frames.size, 0);
  assert.equal(context.clearRect.mock.callCount(), clears);
  resize();
  assert.equal(context.fillText.mock.callCount(), 2);
  video.currentTime = 720;
  video.dispatchEvent(new Event('seeked'));
  assert.equal(requests.at(-1), '/segment/3');
  assert.equal(frames.size, 0);
  video.paused = false;
  video.dispatchEvent(new Event('play'));
  assert.equal(frames.size, 1);
  button.dispatchEvent(new Event('click'));
  assert.equal(frames.size, 0);
  button.dispatchEvent(new Event('click'));
  assert.equal(frames.size, 1);
  overlay.dispose();
  video.dispatchEvent(new Event('play'));
  assert.equal(frames.size, 0);
  assert.equal(nodes.size, 0);
});

test('an observer failure removes partially installed danmaku controls', (t) => {
  const { mount, nodes, frames } = danmakuFixture(t);
  t.mock.method(ResizeObserver.prototype, 'observe', () => { throw new Error('unavailable'); });
  assert.throws(mount, /unavailable/);
  assert.equal(nodes.size, 0);
  assert.equal(frames.size, 0);
});
