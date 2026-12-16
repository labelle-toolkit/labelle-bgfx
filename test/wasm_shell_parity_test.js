// Parity of the wasm-example page's canvas fit with labelle-web's default
// shell (labelle-bgfx#265). example/wasm_shell.html copies the rule from
// labelle-web's src/shell/loader.js (`fit()`, `fitCanvas: 'auto'`) and the
// `#canvas` CSS from src/shell/index.html. This test runs the same scenarios
// against both, with labelle-web's files at LABELLE_WEB_COMMIT, so a change
// to the rule there fails here when the commit is bumped, instead of the demo
// silently drifting.
//
// CI checks labelle-web out at that commit and sets LABELLE_WEB_SHELL_DIR to
// its src/shell. Without it the two files are fetched from GitHub at the
// commit. Either way their SHA-256 must match LABELLE_WEB_SHA256 (line
// endings normalised to LF), so a moved ref or a corrupt download fails
// loudly instead of testing something else.
//
// Run from the repository root: node --test test/wasm_shell_parity_test.js
const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { before, test } = require('node:test');

/** The labelle-web commit (release v0.7.3) the demo page matches. Bump it,
 * with the hashes below and in ci.yml, together with the page. */
const LABELLE_WEB_COMMIT = '9176f490c1e446b6449d01c0df3b1199dad1e901';
const LABELLE_WEB_SHA256 = {
    'loader.js': '5a12825f46c9597b26a67e9aac4677cf97758bdd4e62a188bd27042e6cad508b',
    'index.html': 'f7d1e978bfaf4517cee1fe83c0b0c4845f217bf2e4cfad9da33b13945150136d',
};

const demoHtml = readFileSync('example/wasm_shell.html', 'utf8');
let webLoader;
let webIndex;

/** `text` with LF line endings, after checking it is the pinned file. */
function pinned(name, text) {
    const lf = text.replace(/\r\n/g, '\n');
    const digest = createHash('sha256').update(lf, 'utf8').digest('hex');
    assert.equal(digest, LABELLE_WEB_SHA256[name], `labelle-web ${name} is not the file at ${LABELLE_WEB_COMMIT}`);
    return lf;
}

before(async () => {
    const dir = process.env.LABELLE_WEB_SHELL_DIR;
    const base = `https://raw.githubusercontent.com/labelle-toolkit/labelle-web/${LABELLE_WEB_COMMIT}/src/shell/`;
    const get = async name => {
        if (dir) return readFileSync(path.join(dir, name), 'utf8');
        let error;
        for (let attempt = 0; attempt < 3; attempt++) {
            try {
                const response = await fetch(base + name);
                if (response.ok) return response.text();
                error = new Error(`HTTP ${response.status}`);
            } catch (e) {
                error = e;
            }
        }
        throw new Error(`fetching labelle-web ${LABELLE_WEB_COMMIT} ${name}: ${error.message}`);
    };
    webLoader = pinned('loader.js', await get('loader.js'));
    webIndex = pinned('index.html', await get('index.html'));
});

/** The `fitCanvas` option labelle-web's index.html passes to `install`. */
function webFitCanvas() {
    const call = webIndex.match(/LabelleLoader\.install\([\s\S]*?\n\s*\}\);/);
    assert.ok(call, "labelle-web's index.html calls LabelleLoader.install");
    const option = call[0].match(/\bfitCanvas:\s*('auto'|true|false)/);
    assert.ok(option, "labelle-web's index.html passes a literal fitCanvas");
    return option[1] === "'auto'" ? 'auto' : option[1] === 'true';
}

/** A canvas and a window with one pending animation frame, as both pages see them. */
function environment(dpr) {
    const canvas = {
        id: 'canvas', width: 1024, height: 768, clientWidth: 800, clientHeight: 600,
        addEventListener() {},
    };
    let frame = null;
    const window = {
        devicePixelRatio: dpr,
        requestAnimationFrame(fn) { frame = fn; return 1; },
        cancelAnimationFrame() { frame = null; },
        addEventListener() {},
        removeEventListener() {},
    };
    return { canvas, window, tick: () => frame && frame() };
}

/**
 * The demo page: its inline script with `window.Module` already there. The
 * --pre-js setting the flag runs inside the emitted wasm_demo.js, later.
 */
function demoPage(dpr) {
    const env = environment(dpr);
    const module = env.window.Module = {};
    const document = { getElementById: id => (id === 'canvas' ? env.canvas : null) };
    const scripts = [...demoHtml.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
    vm.runInNewContext(scripts[0], { window: env.window, document });
    return { ...env, preJs() { module.labelleCanvasResizable = true; } };
}

/**
 * labelle-web's shell: loader.js installed with the `fitCanvas` its
 * index.html passes (`'auto'`). The pre-js runs inside game.js, before Emscripten calls
 * `instantiateWasm`, which is where 'auto' checks the flag again.
 */
function webPage(dpr) {
    const env = environment(dpr);
    const context = { ...env.window, fetch: () => new Promise(() => {}), console };
    context.globalThis = context;
    vm.runInNewContext(webLoader, context);
    const module = context.LabelleLoader.install({}, { canvas: env.canvas, fitCanvas: webFitCanvas() });
    return {
        ...env,
        window: context,
        preJs() {
            module.labelleCanvasResizable = true;
            module.instantiateWasm({}, () => {});
        },
    };
}

const pages = { 'the wasm-example page': demoPage, "labelle-web's shell": webPage };

/** One scenario's canvas sizes, recorded after each step. */
function run(makePage, steps) {
    const page = makePage(2);
    const sizes = [];
    for (const step of steps) {
        step(page);
        page.tick();
        sizes.push([page.canvas.width, page.canvas.height]);
    }
    return sizes;
}

const scenarios = {
    'leaves the buffer alone until the module says it follows resizes': [
        () => {},
        page => page.preJs(),
    ],
    'follows the CSS box x devicePixelRatio, rounded': [
        page => page.preJs(),
        page => { page.canvas.clientWidth = 1920; page.canvas.clientHeight = 1080; },
        page => { page.window.devicePixelRatio = 1.5; },
        // Half device pixels: 499.5 x 151.5 round up.
        page => { page.canvas.clientWidth = 333; page.canvas.clientHeight = 101; },
        // A high-density screen: no cap on the ratio.
        page => { page.window.devicePixelRatio = 3; },
    ],
    'corrects a buffer a backend reset, every frame': [
        page => page.preJs(),
        page => { page.canvas.width = 1024; page.canvas.height = 768; },
    ],
    'never sizes the buffer below 1x1': [
        page => page.preJs(),
        page => { page.canvas.clientWidth = 0; page.canvas.clientHeight = 0; },
    ],
    'treats a missing devicePixelRatio as 1': [
        page => page.preJs(),
        page => { page.window.devicePixelRatio = undefined; },
    ],
};

for (const [name, steps] of Object.entries(scenarios)) {
    test(`same canvas sizes on both pages: ${name}`, () => {
        const [demo, web] = Object.values(pages).map(makePage => run(makePage, steps));
        assert.deepEqual(demo, web);
    });
}

test('the scenarios do resize the canvas (not two pages that both do nothing)', () => {
    for (const [label, makePage] of Object.entries(pages)) {
        const sizes = run(makePage, scenarios['follows the CSS box x devicePixelRatio, rounded']);
        assert.deepEqual(sizes, [[1600, 1200], [3840, 2160], [2880, 1620], [500, 152], [999, 303]], label);
    }
});

test("labelle-web's shell fits the canvas only for resize-aware renderers ('auto')", () => {
    assert.equal(webFitCanvas(), 'auto');
});

test("both pages style #canvas the same way", () => {
    const rule = html => {
        const match = html.match(/#canvas\s*\{([^}]*)\}/);
        assert.ok(match, 'a #canvas rule');
        return match[1].replace(/\s+/g, ' ').trim();
    };
    assert.equal(rule(demoHtml), rule(webIndex));
});
