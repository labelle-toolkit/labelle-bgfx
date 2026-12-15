// The wasm-example page (example/wasm_shell.html, labelle-bgfx#247): its inline
// script fits the canvas drawing buffer to the CSS box x devicePixelRatio once
// the module sets Module.labelleCanvasResizable, as labelle-web's shell does.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const vm = require('node:vm');
const { test } = require('node:test');

const html = readFileSync('example/wasm_shell.html', 'utf8');

function page({ module, dpr = 2 } = {}) {
    const canvas = {
        id: 'canvas', width: 1024, height: 768, clientWidth: 800, clientHeight: 600,
        addEventListener() {},
    };
    let frame = null;
    const window = {
        devicePixelRatio: dpr,
        requestAnimationFrame(fn) { frame = fn; return 1; },
    };
    if (module) window.Module = module;
    const document = { getElementById: id => (id === 'canvas' ? canvas : null) };
    const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
    assert.equal(scripts.length, 1, 'one inline script');
    vm.runInNewContext(scripts[0], { window, document });
    return { canvas, window, tick: () => frame() };
}

test('emcc placeholder and the #canvas element bgfx renders into are present', () => {
    assert.match(html, /\{\{\{ SCRIPT \}\}\}/);
    assert.match(html, /<canvas id="canvas"/);
    // The page's script must run before emcc's, so Module.canvas is set first.
    assert.ok(html.indexOf('<script>') < html.indexOf('{{{ SCRIPT }}}'));
});

test('installs Module.canvas and keeps an existing Module', () => {
    const module = { print() {} };
    const { canvas, window } = page({ module });
    assert.equal(window.Module, module);
    assert.equal(module.canvas, canvas);
});

test('leaves the buffer alone until the module says it follows resizes', () => {
    const { canvas, window, tick } = page();
    tick();
    assert.deepEqual([canvas.width, canvas.height], [1024, 768]);
    window.Module.labelleCanvasResizable = true; // the --pre-js ran
    tick();
    assert.deepEqual([canvas.width, canvas.height], [1600, 1200]);
});

test('follows viewport and devicePixelRatio changes every frame', () => {
    const { canvas, window, tick } = page({ module: { labelleCanvasResizable: true }, dpr: 1 });
    assert.deepEqual([canvas.width, canvas.height], [800, 600]);
    canvas.clientWidth = 1920; canvas.clientHeight = 1080; // fullscreen
    window.devicePixelRatio = 1.5;
    tick();
    assert.deepEqual([canvas.width, canvas.height], [2880, 1620]);
    canvas.width = 1024; // a backend reset the buffer during init
    tick();
    assert.equal(canvas.width, 2880);
    canvas.clientWidth = 0; canvas.clientHeight = 0; // never a zero-size buffer
    tick();
    assert.deepEqual([canvas.width, canvas.height], [1, 1]);
});
