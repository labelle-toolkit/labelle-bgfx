// Headless-browser smoke test for the emitted wasm example page
// (labelle-bgfx#267). The wasm-example CI job used to check only that
// wasm_demo.{html,js,wasm} exist, so a Debug build that aborted at runtime
// (bx's memory tracking needs -sUSE_OFFSET_CONVERTER) stayed green.
//
// Serves a directory over HTTP, opens the page in headless Chromium (WebGL2
// through SwiftShader), waits, and fails on any uncaught page error, any
// emscripten `Aborted(...)`, a runtime that never ran `main`, or a page that
// never reaches bgfx's sprite-shader init.
//
// Usage: node test/wasm_page_smoke.js <dir> <page.html> [seconds]
// Needs the `playwright` package resolvable (e.g. via NODE_PATH) and its
// Chromium installed (`npx playwright install chromium`).
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const { chromium } = require('playwright');

const [root, pageName, secondsArg] = process.argv.slice(2);
if (!root || !pageName) {
    console.error('usage: node test/wasm_page_smoke.js <dir> <page.html> [seconds]');
    process.exit(2);
}
const rootAbs = path.resolve(root);
const seconds = Number(secondsArg || 10);
const ready = /bgfx: sprite shaders initialized/;
const types = { '.html': 'text/html', '.js': 'text/javascript', '.wasm': 'application/wasm' };

const server = http.createServer((req, res) => {
    const rel = decodeURIComponent(req.url.split('?')[0]);
    const file = path.resolve(rootAbs, `.${rel}`);
    if (!file.startsWith(rootAbs + path.sep)) {
        res.writeHead(403);
        res.end();
        return;
    }
    fs.readFile(file, (err, data) => {
        if (err) {
            res.writeHead(404);
            res.end();
            return;
        }
        res.writeHead(200, { 'Content-Type': types[path.extname(file)] || 'application/octet-stream' });
        res.end(data);
    });
});

server.listen(0, '127.0.0.1', async () => {
    const errors = [];
    let sawReady = false;
    const browser = await chromium.launch({ args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader'] });
    try {
        const page = await browser.newPage();
        page.on('pageerror', (e) => errors.push(`pageerror: ${e.stack || e.message}`));
        page.on('console', (m) => {
            const text = m.text();
            console.log(`[console.${m.type()}] ${text}`);
            if (/Aborted\(/.test(text)) errors.push(`abort: ${text}`);
            if (ready.test(text)) sawReady = true;
        });
        await page.goto(`http://127.0.0.1:${server.address().port}/${pageName}`);
        await page.waitForTimeout(seconds * 1000);
        const calledRun = await page.evaluate(() => typeof Module !== 'undefined' && !!Module.calledRun);
        if (!calledRun) errors.push('Module.calledRun is not set: main never ran');
        if (!sawReady) errors.push(`no console line matched ${ready}`);
    } finally {
        await browser.close();
        server.close();
    }
    if (errors.length) {
        console.error(`FAIL: ${pageName}\n${errors.join('\n')}`);
        process.exit(1);
    }
    console.log(`OK: ${pageName} ran ${seconds}s with no page errors`);
});
