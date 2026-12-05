'use strict';
// The shared renderer behind util/mermaid.lua and util/html_block.lua.
//
// One Node process, and one Chrome inside it, serves every Neovim on the
// machine. It is started on demand by the first request, listens on a Unix
// socket in Neovim's cache directory, renders one picture at a time, and exits
// after a short idle, so a machine with several Neovims never keeps several
// browsers around. The Lua side keeps the cache, the padding to whole cells and
// the blank-picture check; this process only draws the page.
//
// Protocol: one JSON object per line. A request is
//   { id, kind: "html", html, width, scale, out, timeout? }
//   { id, kind: "mermaid", source, config, scale, out, timeout? }
//   { id, kind: "excalidraw", scene, scale, target_px?, max_pixels?, theme?, out, timeout? }
// A response is { id, ok, error?, fatal? }. `fatal` means this machine cannot
// run the worker at all (no puppeteer, no Chrome, no mermaid), so the caller
// stops asking; a plain error is a problem with the page or the diagram.
//
// Chrome is resolved from SEA_CHROME, PUPPETEER_EXECUTABLE_PATH, CHROME_PATH or
// PATH, and puppeteer/mermaid from the global npm tree (where mmdc lives).
// Excalidraw needs SEA_EXCALIDRAW: a directory with renderer.js and fonts/*.woff2.

const fs = require('fs');
const net = require('net');
const path = require('path');
const cp = require('child_process');

const argv = process.argv.slice(2);
function opt(name, fallback) {
  const i = argv.indexOf('--' + name);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : fallback;
}

const CHECK = argv.includes('--check');
const SOCK = opt('socket', '');
const IDLE = Number(opt('idle', '20000')) || 20000;
const LOG = opt('log', '');
// The vendored Excalidraw renderer (lua/util/excalidraw): renderer.js plus
// fonts/*.woff2. Nothing is downloaded; the page runs from this directory.
const EXCALIDRAW = opt('excalidraw', process.env.SEA_EXCALIDRAW || '') || '';
const EXCALIDRAW_RENDERER = EXCALIDRAW ? path.join(EXCALIDRAW, 'renderer.js') : '';
const EXCALIDRAW_ORIGIN = 'http://excalidraw-renderer.local';

function hasExcalidraw() {
  try {
    return !!EXCALIDRAW_RENDERER && fs.statSync(EXCALIDRAW_RENDERER).isFile();
  } catch (e) {
    return false;
  }
}

function log(...parts) {
  if (!LOG) return;
  try {
    fs.appendFileSync(LOG, `[${new Date().toISOString()}] ${parts.join(' ')}\n`);
  } catch (e) {
    /* nowhere to write it */
  }
}

if (!CHECK) {
  // The Neovim that started this process may exit at any moment and close the
  // pipe this process inherited: writing to it would fail, so send everything
  // to the log (or nowhere) instead.
  const sink = () => true;
  process.stdout.write = sink;
  process.stderr.write = sink;
  process.on('unhandledRejection', (e) => log('unhandled rejection:', (e && e.stack) || e));
  process.on('uncaughtException', (e) => {
    log('uncaught exception:', (e && e.stack) || e);
    process.exit(1);
  });
  try {
    const st = fs.statSync(LOG);
    if (st.size > 1024 * 1024) fs.truncateSync(LOG, 0);
  } catch (e) {
    /* no log yet */
  }
}

function which(name) {
  for (const dir of (process.env.PATH || '').split(path.delimiter)) {
    if (!dir) continue;
    const full = path.join(dir, name);
    try {
      fs.accessSync(full, fs.constants.X_OK);
      return full;
    } catch (e) {
      /* not here */
    }
  }
  return '';
}

let npmRoot;
function globalRoot() {
  if (npmRoot !== undefined) return npmRoot;
  npmRoot = process.env.SEA_NPM_ROOT || '';
  if (!npmRoot) {
    // mmdc is a symlink into the global npm tree, which names the tree without
    // starting npm (about a second).
    try {
      const exe = which('mmdc');
      const real = exe ? fs.realpathSync(exe) : '';
      const mark = path.sep + '@mermaid-js' + path.sep + 'mermaid-cli' + path.sep;
      const at = real.indexOf(mark);
      if (at > 0) npmRoot = real.slice(0, at);
    } catch (e) {
      /* no mmdc here */
    }
  }
  if (!npmRoot) {
    try {
      npmRoot = cp
        .execFileSync('npm', ['root', '-g'], {
          encoding: 'utf8',
          timeout: 10000,
          stdio: ['ignore', 'pipe', 'ignore'],
        })
        .trim();
    } catch (e) {
      npmRoot = '';
    }
  }
  return npmRoot;
}

let puppeteer;
function loadPuppeteer() {
  if (puppeteer !== undefined) return puppeteer;
  puppeteer = null;
  const tries = [];
  if (process.env.SEA_PUPPETEER) tries.push(process.env.SEA_PUPPETEER);
  const root = globalRoot();
  if (root) {
    tries.push(path.join(root, '@mermaid-js', 'mermaid-cli', 'node_modules', 'puppeteer'));
    tries.push(path.join(root, 'puppeteer'));
  }
  tries.push('puppeteer');
  for (const candidate of tries) {
    try {
      puppeteer = require(candidate);
      log('puppeteer from', candidate);
      return puppeteer;
    } catch (e) {
      /* try the next one */
    }
  }
  return puppeteer;
}

let mermaidBundle;
function findMermaid() {
  if (mermaidBundle !== undefined) return mermaidBundle;
  mermaidBundle = '';
  const explicit = process.env.SEA_MERMAID_BUNDLE;
  if (explicit && fs.existsSync(explicit)) {
    mermaidBundle = explicit;
    return mermaidBundle;
  }
  const root = globalRoot();
  const list = [];
  if (root) {
    const dist = path.join(root, '@mermaid-js', 'mermaid-cli', 'node_modules', 'mermaid', 'dist');
    list.push(path.join(dist, 'mermaid.min.js'), path.join(dist, 'mermaid.js'));
  }
  for (const candidate of list) {
    if (fs.existsSync(candidate)) {
      mermaidBundle = candidate;
      break;
    }
  }
  return mermaidBundle;
}

let chrome;
function findChrome(pptr) {
  if (chrome !== undefined) return chrome;
  chrome = '';
  const named = [process.env.SEA_CHROME, process.env.PUPPETEER_EXECUTABLE_PATH, process.env.CHROME_PATH];
  for (const candidate of named) {
    if (candidate && fs.existsSync(candidate)) {
      chrome = candidate;
      return chrome;
    }
  }
  for (const name of [
    'google-chrome',
    'google-chrome-stable',
    'chromium',
    'chromium-browser',
    'chrome',
    'chrome-headless-shell',
  ]) {
    const found = which(name);
    if (found) {
      chrome = found;
      return chrome;
    }
  }
  for (const candidate of [
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
  ]) {
    if (fs.existsSync(candidate)) {
      chrome = candidate;
      return chrome;
    }
  }
  if (pptr) {
    try {
      const found = pptr.executablePath();
      if (found && fs.existsSync(found)) chrome = found;
    } catch (e) {
      /* not downloaded */
    }
  }
  return chrome;
}

if (CHECK) {
  const pptr = loadPuppeteer();
  const found = pptr ? findChrome(pptr) : '';
  const mermaid = findMermaid();
  process.stdout.write(
    JSON.stringify({ puppeteer: !!pptr, chrome: found, mermaid: !!mermaid, excalidraw: hasExcalidraw() }) + '\n'
  );
  process.exit(pptr && found ? 0 : 1);
}

if (!SOCK) {
  log('no socket to listen on');
  process.exit(2);
}

// ---------------------------------------------------------------------------
// browser

let browser = null;
let htmlPage = null;
let mermaidPage = null;
let excalidrawPage = null;
let mermaidId = 0;
let tools = null;

function fatal(message) {
  const error = new Error(message);
  error.fatal = true;
  return error;
}

function ensureTools() {
  if (tools) return tools;
  const pptr = loadPuppeteer();
  tools = { puppeteer: pptr, chrome: pptr ? findChrome(pptr) : '', mermaid: findMermaid() };
  log(
    'tools:',
    JSON.stringify({ puppeteer: !!pptr, chrome: tools.chrome, mermaid: !!tools.mermaid })
  );
  return tools;
}

async function resetBrowser() {
  const old = browser;
  browser = null;
  htmlPage = null;
  mermaidPage = null;
  excalidrawPage = null;
  if (!old) return;
  try {
    const child = old.process && old.process();
    if (child) child.kill('SIGKILL');
    else await old.close();
  } catch (e) {
    /* already gone */
  }
}

async function ensureBrowser() {
  if (browser && browser.connected) return browser;
  await resetBrowser();
  const t = ensureTools();
  if (!t.puppeteer) throw fatal('puppeteer is not installed next to mmdc');
  if (!t.chrome) throw fatal('no Chrome for the render worker');
  const shell = /headless-shell/.test(t.chrome);
  const args = [
    '--disable-gpu',
    '--hide-scrollbars',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-extensions',
    '--disable-background-networking',
    '--disable-sync',
    '--disable-dev-shm-usage',
  ];
  if (typeof process.getuid === 'function' && process.getuid() === 0) {
    args.push('--no-sandbox');
  }
  browser = await t.puppeteer.launch({
    executablePath: t.chrome,
    headless: shell ? 'shell' : true,
    args,
  });
  browser.on('disconnected', () => {
    browser = null;
    htmlPage = null;
    mermaidPage = null;
    excalidrawPage = null;
  });
  log('browser started');
  return browser;
}

// Pages may only read data: URIs: the diagram and the block are self-contained,
// so nothing is fetched from the network or from a file.
function noNetwork(page) {
  page.on('request', (request) => {
    if (/^(data|about|blob):/i.test(request.url())) request.continue().catch(() => {});
    else request.abort().catch(() => {});
    return undefined;
  });
  return page.setRequestInterception(true);
}

async function getHtmlPage() {
  await ensureBrowser();
  if (htmlPage) return htmlPage;
  const page = await browser.newPage();
  await noNetwork(page);
  htmlPage = page;
  return page;
}

async function getMermaidPage() {
  await ensureBrowser();
  if (mermaidPage) return mermaidPage;
  const t = ensureTools();
  if (!t.mermaid) throw fatal('mermaid is not installed next to mmdc');
  const page = await browser.newPage();
  await noNetwork(page);
  // mermaid-cli's layout: a page 800 CSS px wide with the browser's 8 px body
  // margin, so a diagram is as wide as mmdc would have drawn it.
  await page.setViewport({ width: 800, height: 600, deviceScaleFactor: 2 });
  await page.setContent('<!doctype html><html><body><div id="sea"></div></body></html>', {
    waitUntil: 'load',
  });
  await page.addScriptTag({ path: t.mermaid });
  const loaded = await page.evaluate(() => typeof globalThis.mermaid !== 'undefined');
  if (!loaded) throw fatal('mermaid did not load in the browser');
  mermaidPage = page;
  log('mermaid page ready');
  return page;
}

async function renderHtml(req) {
  const page = await getHtmlPage();
  // element.screenshot() with captureBeyondViewport never finishes while the
  // tab is in the background, and the other page (mermaid) may have been in
  // front since the last request.
  await page.bringToFront();
  await page.setViewport({
    width: Math.max(8, req.width | 0),
    height: 1000,
    deviceScaleFactor: req.scale || 2,
  });
  await page.setContent(req.html, { waitUntil: 'load' });
  await page.evaluate(() => document.fonts.ready);
  const element = await page.$('#sea');
  if (!element) throw new Error('the page has no block to draw');
  await element.screenshot({ path: req.out, omitBackground: true, captureBeyondViewport: true });
}

async function renderMermaid(req) {
  const page = await getMermaidPage();
  // See renderHtml: a background tab never finishes an element screenshot.
  await page.bringToFront();
  await page.setViewport({ width: 800, height: 600, deviceScaleFactor: req.scale || 2 });
  const id = `sea-diagram-${++mermaidId}`;
  await page.evaluate(
    async (source, config, ident) => {
      const mermaid = globalThis.mermaid;
      const host = document.getElementById('sea');
      mermaid.initialize(Object.assign({ startOnLoad: false }, config || {}));
      const { svg } = await mermaid.render(ident, source, host);
      host.innerHTML = svg;
      await document.fonts.ready;
    },
    req.source,
    req.config || null,
    id
  );
  const element = await page.$('#sea svg');
  if (!element) throw new Error('mermaid drew no diagram');
  await element.screenshot({ path: req.out, omitBackground: true, captureBeyondViewport: true });
}

// The vendored Excalidraw renderer imports fonts from its own origin, so the
// page is served from a fake host through request interception: only that host,
// and only the bundle and the font files in it. Like the other pages it fetches
// nothing else (no excalidraw.com, no CDN); a font it does not carry falls back
// to the system font.
async function getExcalidrawPage() {
  await ensureBrowser();
  if (excalidrawPage) return excalidrawPage;
  if (!hasExcalidraw()) throw fatal('the excalidraw renderer is not installed');
  const fonts = path.join(EXCALIDRAW, 'fonts');
  const page = await browser.newPage();
  page.on('request', (request) => {
    const abort = () => request.abort().catch(() => {});
    let url;
    try {
      url = new URL(request.url());
    } catch (e) {
      return abort();
    }
    if (url.origin !== EXCALIDRAW_ORIGIN) return abort();
    const respond = (file, type) => {
      try {
        return request.respond({ status: 200, contentType: type, body: fs.readFileSync(file) }).catch(() => {});
      } catch (e) {
        return abort();
      }
    };
    if (url.pathname === '/') {
      return respondEmptyPage(request);
    }
    if (url.pathname === '/renderer.js') return respond(EXCALIDRAW_RENDERER, 'text/javascript');
    if (/^\/fonts\/[0-9a-f]{64}\.woff2$/.test(url.pathname)) {
      return respond(path.join(fonts, path.basename(url.pathname)), 'font/woff2');
    }
    return abort();
  });
  await page.setRequestInterception(true);
  await page.goto(EXCALIDRAW_ORIGIN + '/', { waitUntil: 'load' });
  // The CLI installs the same workaround before exporting: its export waits on
  // document.fonts.ready, which never settles for a face that failed to load.
  await page.evaluate(() => {
    const faces = document.fonts;
    faces.check = () => false;
    const load = faces.load.bind(faces);
    faces.load = async (name, text) => {
      try {
        return await load(name, text);
      } catch (e) {
        await Promise.allSettled([...faces].filter((f) => f.status === 'loading').map((f) => f.loaded));
        throw e;
      }
    };
  });
  excalidrawPage = page;
  log('excalidraw page ready');
  return page;
}

function respondEmptyPage(request) {
  return request
    .respond({
      status: 200,
      contentType: 'text/html',
      body: '<!doctype html><html><body></body></html>',
    })
    .catch(() => {});
}

async function renderExcalidraw(req) {
  const page = await getExcalidrawPage();
  // See renderHtml: a background tab never finishes an element screenshot; a
  // canvas is not an element, but the page still has to be frontmost to paint.
  await page.bringToFront();
  const res = await page.evaluate(
    async (text, opts) => {
      const { exportToCanvas } = await import('/renderer.js');
      const scene = JSON.parse(text);
      const padding = 20;
      let px = [1, 1];
      const canvas = await exportToCanvas({
        data: {
          elements: scene.elements || [],
          files: scene.files || {},
          appState: scene.appState || {},
        },
        config: {
          exportingFrame: null,
          canvasBackgroundColor: opts.background || false,
          theme: opts.theme || (scene.appState && scene.appState.theme) || 'light',
          padding,
          fit: 'none',
          position: 'topLeft',
          getDimensions: (w, h) => {
            const R = Math.max(1, w + padding * 2);
            const S = Math.max(1, h + padding * 2);
            let scale = Math.max(0.05, opts.scale || 2);
            if (opts.target_px) scale = Math.min(scale, opts.target_px / R);
            if (opts.max_pixels) scale = Math.min(scale, Math.sqrt(opts.max_pixels / (R * S)));
            scale = Math.max(scale, 0.05);
            px = [Math.max(1, Math.round(R * scale)), Math.max(1, Math.round(S * scale))];
            return {
              width: px[0] / scale - padding * 2,
              height: px[1] / scale - padding * 2,
              scale,
            };
          },
        },
      });
      const url = canvas.toDataURL('image/png');
      return { data: url.slice(url.indexOf(',') + 1), width: canvas.width, height: canvas.height };
    },
    String(req.scene || ''),
    {
      scale: Number(req.scale) || 2,
      target_px: Number(req.target_px) || 0,
      max_pixels: Number(req.max_pixels) || 12000000,
      background: req.background === true,
      theme: req.theme || '',
    }
  );
  fs.writeFileSync(req.out, Buffer.from(res.data, 'base64'));
  return res;
}

function withTimeout(work, ms, what) {
  let timer;
  const limit = new Promise((_, reject) => {
    timer = setTimeout(() => {
      const error = new Error(`${what} timed out`);
      error.timeout = true;
      reject(error);
    }, ms);
  });
  return Promise.race([work.finally(() => clearTimeout(timer)), limit]);
}

async function handle(req) {
  // A client newer than this worker may ask for a kind it cannot draw: say so, fatally, so the
  // client draws that kind itself instead of asking again.
  if (req.kind !== 'mermaid' && req.kind !== 'html' && req.kind !== 'excalidraw') {
    return { ok: false, fatal: true, error: `unknown kind ${String(req.kind).slice(0, 40)}` };
  }
  const limit = Number(req.timeout) || (req.kind === 'mermaid' ? 60000 : 30000);
  const what = req.kind === 'mermaid' ? 'the diagram' : req.kind === 'excalidraw' ? 'the drawing' : 'the block';
  const started = Date.now();
  log('start:', req.kind, req.id);
  const work =
    req.kind === 'mermaid' ? renderMermaid(req) : req.kind === 'excalidraw' ? renderExcalidraw(req) : renderHtml(req);
  work.catch(() => {}); // a timeout leaves this promise to reject on its own
  try {
    await withTimeout(work, limit, what);
    log('done:', req.kind, req.id, Date.now() - started + 'ms');
    return { ok: true };
  } catch (e) {
    if (e && e.timeout) resetBrowser();
    log('fail:', req.kind, req.id, Date.now() - started + 'ms', (e && e.message) || e);
    return { ok: false, fatal: !!(e && e.fatal), error: String((e && e.message) || e).slice(0, 400) };
  }
}

// ---------------------------------------------------------------------------
// server: one request at a time, in arrival order

let queue = Promise.resolve();
let busy = 0;
let lastActive = Date.now();
let stopping = false;

const server = net.createServer((socket) => {
  let buffer = '';
  socket.setEncoding('utf8');
  socket.on('error', () => {});
  socket.on('data', (chunk) => {
    buffer += chunk;
    let newline;
    while ((newline = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (!line.trim()) continue;
      let req;
      try {
        req = JSON.parse(line);
      } catch (e) {
        socket.write(JSON.stringify({ ok: false, error: 'bad request' }) + '\n');
        continue;
      }
      lastActive = Date.now();
      busy++;
      queue = queue
        .then(async () => {
          const res = await handle(req);
          busy--;
          lastActive = Date.now();
          try {
            socket.write(JSON.stringify(Object.assign({ id: req.id }, res)) + '\n');
          } catch (e) {
            /* the caller gave up */
          }
        })
        .catch((e) => {
          busy--;
          lastActive = Date.now();
          log('queue:', (e && e.stack) || e);
        });
    }
  });
});

function shutdown(why) {
  if (stopping) return;
  stopping = true;
  log('exit:', why);
  clearInterval(idle);
  try {
    server.close();
  } catch (e) {
    /* not listening */
  }
  try {
    fs.unlinkSync(SOCK);
  } catch (e) {
    /* already gone */
  }
  try {
    const child = browser && browser.process && browser.process();
    if (child) child.kill('SIGKILL');
  } catch (e) {
    /* already gone */
  }
  process.exit(0);
}

const idle = setInterval(() => {
  if (busy === 0 && Date.now() - lastActive >= IDLE && queue !== null) shutdown('idle');
}, 1000);

server.on('error', (e) => {
  if (e && e.code === 'EADDRINUSE') {
    // Another Neovim may have started one just now. If it answers, leave it
    // alone; a socket left by a killed process is replaced.
    const probe = net.connect(SOCK);
    probe.once('connect', () => {
      probe.destroy();
      process.exit(0);
    });
    probe.once('error', () => {
      try {
        fs.unlinkSync(SOCK);
      } catch (err) {
        /* gone */
      }
      server.listen(SOCK);
    });
    return;
  }
  log('server error:', (e && e.stack) || e);
  process.exit(1);
});

try {
  fs.mkdirSync(path.dirname(SOCK), { recursive: true });
} catch (e) {
  /* created by the caller */
}

server.listen(SOCK, () => {
  try {
    fs.chmodSync(SOCK, 0o600);
  } catch (e) {
    /* not fatal */
  }
  log('listening:', SOCK, 'idle', IDLE);
});

process.on('SIGTERM', () => shutdown('signal'));
process.on('SIGINT', () => shutdown('signal'));
