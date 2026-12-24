// Browser regression test for the offline WebUI.
// Uses synthetic placeholder data only. Skipped when Chromium is unavailable,
// unless WGKSU_REQUIRE_CHROMIUM=1 is set. CHROMIUM selects the executable and
// WGKSU_WEBROOT can point at an alternate copy of webroot for A/B checks.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const webroot = process.env.WGKSU_WEBROOT
  ? path.resolve(process.env.WGKSU_WEBROOT)
  : path.join(repo, 'webroot');
const mockSource = fs.readFileSync(
  path.join(repo, 'tests/helpers/mock-ksu-webui.js'),
  'utf8'
);

const chromium = process.env.CHROMIUM || 'chromium';
const requireChromium = /^(1|true|yes|on)$/i.test(
  String(process.env.WGKSU_REQUIRE_CHROMIUM || '').trim()
);
const probe = spawnSync(chromium, ['--version'], { stdio: 'ignore' });
if (probe.error || probe.status !== 0) {
  if (requireChromium) {
    const reason = probe.error ? probe.error.message : `exit status ${probe.status}`;
    console.error(
      `ERROR: Chromium is required (WGKSU_REQUIRE_CHROMIUM=1) but '${chromium}' is unavailable (${reason}). ` +
        'Set CHROMIUM to a Chromium/Chrome executable.'
    );
    process.exit(1);
  }
  console.log(`SKIP: ${chromium} not found; WebUI runtime checks were not run`);
  process.exit(0);
}

const mime = {
  '.html': 'text/html; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8'
};
const server = http.createServer((req, res) => {
  const urlPath = (req.url || '/').split('?')[0];
  if (urlPath === '/favicon.ico') {
    res.writeHead(204);
    res.end();
    return;
  }
  const rel = urlPath === '/' ? 'index.html' : urlPath.replace(/^\/+/, '');
  const file = path.resolve(webroot, rel);
  if (!file.startsWith(webroot + path.sep) && file !== path.join(webroot, 'index.html')) {
    res.writeHead(403);
    res.end();
    return;
  }
  if (!fs.existsSync(file) || !fs.statSync(file).isFile()) {
    res.writeHead(404);
    res.end('Not found');
    return;
  }
  res.writeHead(200, {
    'Content-Type': mime[path.extname(file)] || 'application/octet-stream',
    'Cache-Control': 'no-store'
  });
  fs.createReadStream(file).pipe(res);
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const baseUrl = `http://127.0.0.1:${server.address().port}/`;

const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wgksu-webui-runtime-'));
const chrome = spawn(
  chromium,
  [
    '--headless=new',
    '--no-sandbox',
    '--disable-gpu',
    '--disable-dev-shm-usage',
    '--disable-background-networking',
    '--no-first-run',
    '--remote-debugging-port=0',
    '--remote-debugging-address=127.0.0.1',
    `--user-data-dir=${userDataDir}`,
    'about:blank'
  ],
  { stdio: 'ignore' }
);
process.on('exit', () => {
  try {
    chrome.kill('SIGKILL');
  } catch {}
});

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const activePortFile = path.join(userDataDir, 'DevToolsActivePort');
let debugPort = 0;
for (let i = 0; i < 100 && !debugPort; i++) {
  try {
    const lines = fs.readFileSync(activePortFile, 'utf8').trim().split(/\r?\n/);
    const parsed = Number(lines[0]);
    if (Number.isInteger(parsed) && parsed > 0) debugPort = parsed;
  } catch {}
  if (!debugPort) await sleep(120);
}
if (!debugPort) {
  chrome.kill('SIGKILL');
  server.close();
  throw new Error(`Chromium did not publish ${activePortFile}`);
}

// Create and attach to a target owned by this test only; never pick an
// arbitrary page from /json/list.
let ownTarget = null;
for (let i = 0; i < 50 && !ownTarget; i++) {
  try {
    const res = await fetch(`http://127.0.0.1:${debugPort}/json/new?about:blank`, {
      method: 'PUT'
    });
    if (res.ok) {
      const info = await res.json();
      if (info && info.id && info.webSocketDebuggerUrl) ownTarget = info;
    }
  } catch {}
  if (!ownTarget) await sleep(120);
}
if (!ownTarget) {
  chrome.kill('SIGKILL');
  server.close();
  throw new Error('Chromium did not create an owned test target');
}
const wsUrl = ownTarget.webSocketDebuggerUrl;

const ws = new WebSocket(wsUrl);
await new Promise((resolve, reject) => {
  ws.onopen = resolve;
  ws.onerror = reject;
});
let seq = 1;
const pending = new Map();
const consoleErrors = [];
const exceptions = [];
const logErrors = [];
ws.onmessage = (ev) => {
  const msg = JSON.parse(ev.data);
  if (msg.id && pending.has(msg.id)) {
    const p = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) p.reject(new Error(JSON.stringify(msg.error)));
    else p.resolve(msg.result);
    return;
  }
  if (
    msg.method === 'Runtime.consoleAPICalled' &&
    (msg.params.type === 'error' || msg.params.type === 'warning')
  ) {
    consoleErrors.push(
      msg.params.args.map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 200)
    );
  } else if (msg.method === 'Runtime.exceptionThrown') {
    exceptions.push(
      String(
        msg.params.exceptionDetails?.exception?.description ||
          msg.params.exceptionDetails?.text ||
          'exception'
      ).slice(0, 200)
    );
  } else if (msg.method === 'Log.entryAdded' && msg.params.entry.level === 'error') {
    logErrors.push(String(msg.params.entry.text || '').slice(0, 200));
  }
};
ws.onclose = () => {
  for (const p of pending.values()) p.reject(new Error('CDP WebSocket closed'));
  pending.clear();
};
function cdp(method, params = {}, timeoutMs = 20000) {
  const id = seq++;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`CDP timeout: ${method}`));
    }, timeoutMs);
    pending.set(id, {
      resolve: (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      reject: (err) => {
        clearTimeout(timer);
        reject(err);
      }
    });
    try {
      ws.send(JSON.stringify({ id, method, params }));
    } catch (err) {
      clearTimeout(timer);
      pending.delete(id);
      reject(err);
    }
  });
}
async function evalJS(expression) {
  const result = await cdp('Runtime.evaluate', {
    expression,
    awaitPromise: true,
    returnByValue: true
  });
  if (result.exceptionDetails) {
    throw new Error(
      'evaluate failed: ' +
        String(
          result.exceptionDetails.exception?.description ||
            result.exceptionDetails.text ||
            'unknown'
        ).slice(0, 200)
    );
  }
  return result.result.value;
}
async function waitFor(expression, timeoutMs = 7000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      if (await evalJS(expression)) return true;
    } catch {}
    await sleep(60);
  }
  throw new Error('waitFor timed out: ' + expression.slice(0, 100));
}

const passed = [];
const failed = [];
function check(name, condition, detail = '') {
  if (condition) passed.push(name);
  else failed.push({ name, detail: String(detail).slice(0, 240) });
}
async function step(name, fn) {
  try {
    const result = await fn();
    if (typeof result === 'string') check(name, false, result);
    else check(name, result !== false, '');
    return result;
  } catch (err) {
    check(name, false, err?.message || String(err));
    return false;
  }
}

await cdp('Page.enable');
await cdp('Page.bringToFront');
await cdp('Runtime.enable');
await cdp('Log.enable');
const timerTraceSource = `(() => {
  const originalSetTimeout = window.setTimeout.bind(window);
  const originalClearTimeout = window.clearTimeout.bind(window);
  window.__WGKSU_TIMER_TRACE__ = [];
  window.setTimeout = function(callback, delay, ...args) {
    let record = null;
    if (Number(delay) >= 29000) {
      record = {
        delay: Number(delay),
        scheduledDate: Date.now(),
        scheduledPerf: performance.now(),
        firedDate: null,
        firedPerf: null,
        clearedDate: null,
        clearedPerf: null
      };
      window.__WGKSU_TIMER_TRACE__.push(record);
    }
    const wrapped = typeof callback === 'function'
      ? function(...innerArgs) {
          if (record) {
            record.firedDate = Date.now();
            record.firedPerf = performance.now();
          }
          return callback.apply(this, innerArgs);
        }
      : callback;
    const id = originalSetTimeout(wrapped, delay, ...args);
    if (record) record.id = id;
    return id;
  };
  window.clearTimeout = function(id) {
    const record = window.__WGKSU_TIMER_TRACE__.find((entry) => entry.id === id);
    if (record && record.firedDate === null && record.clearedDate === null) {
      record.clearedDate = Date.now();
      record.clearedPerf = performance.now();
    }
    return originalClearTimeout(id);
  };
})();`;
await cdp('Page.addScriptToEvaluateOnNewDocument', { source: timerTraceSource });
await cdp('Page.addScriptToEvaluateOnNewDocument', { source: mockSource });
await cdp('Emulation.setDeviceMetricsOverride', {
  width: 360,
  height: 800,
  deviceScaleFactor: 2,
  mobile: true
});

async function navigate() {
  await cdp('Page.navigate', { url: baseUrl });
  await waitFor(
    `Boolean(window.__MOCK_STATE__ && document.querySelector('#overviewBody .hero-name') && document.getElementById('redactionToggle'))`,
    9000
  );
  await sleep(180);
}
async function setViewport(width, height, mobile = true) {
  await cdp('Emulation.setDeviceMetricsOverride', {
    width,
    height,
    deviceScaleFactor: mobile ? 2 : 1,
    mobile
  });
  await sleep(100);
}
async function openSettings() {
  await evalJS(
    `(() => { if (!document.getElementById('settingsModal').classList.contains('open')) document.getElementById('openSettingsBtn').click(); })()`
  );
  await waitFor(`document.getElementById('settingsModal').classList.contains('open')`);
  await evalJS(
    `(() => { const modal = document.querySelector('#settingsModal .modal'); if (modal) modal.scrollTop = 0; })()`
  );
  await sleep(90);
}
async function closeSettings() {
  await evalJS(
    `(() => { if (document.getElementById('settingsModal').classList.contains('open')) document.getElementById('closeSettingsBtn').click(); })()`
  );
  await waitFor(`!document.getElementById('settingsModal').classList.contains('open')`);
  await sleep(90);
}
async function setPersistentRedaction(on) {
  await openSettings();
  const checked = await evalJS(`document.getElementById('redactionToggle').checked`);
  if (checked !== Boolean(on)) {
    await evalJS(`document.getElementById('redactionToggle').click()`);
  }
  await waitFor(
    `document.getElementById('redactionToggle').checked === ${Boolean(on)} && localStorage.getItem('wgksu_redact') === '${on ? '1' : '0'}'`
  );
  await closeSettings();
}
async function setLang(loc) {
  await openSettings();
  await evalJS(`document.querySelector('[data-lang-val="${loc}"]').click()`);
  await waitFor(`document.documentElement.lang === '${loc}'`, 5000);
  await sleep(120);
  await closeSettings();
}
async function goTab(tab, mobile = true) {
  const selector = mobile
    ? `.bnav-btn[data-tab="${tab}"]`
    : `.desktop-tab[data-tab="${tab}"]`;
  await evalJS(`document.querySelector('${selector}').click()`);
  await waitFor(
    `document.getElementById('panel-${tab}').classList.contains('active')`,
    4000
  );
  await sleep(140);
}
async function goLogTab(tab) {
  await evalJS(`document.querySelector('#logSubTabs [data-logtab="${tab}"]').click()`);
  await waitFor(
    `document.querySelector('#logSubTabs [data-logtab="${tab}"]').getAttribute('aria-selected') === 'true'`,
    4000
  );
  await sleep(140);
}
async function ensureMasked() {
  const checked = await evalJS(`document.getElementById('redactionToggle').checked`);
  if (!checked) await setPersistentRedaction(true);
  await evalJS(
    `(() => { const b = document.getElementById('tempRevealBtn'); if (!b.disabled && b.getAttribute('aria-pressed') === 'true') b.click(); })()`
  );
  await sleep(80);
}

await navigate();

const K = await evalJS('window.__MOCK_K__');
const S = await evalJS('window.__MOCK_S__');
const WG1_PRIV = await evalJS('window.__MOCK_STATE__.wg1Priv');

const sensitivePairs = [
  ['ifacePriv', K.ifacePriv],
  ['ifacePub', K.ifacePub],
  ['peer1Pub', K.peer1Pub],
  ['peer1Psk', K.peer1Psk],
  ['peer2Pub', K.peer2Pub],
  ['peer3Pub', K.peer3Pub],
  ['wg1Priv', WG1_PRIV],
  ['genPriv', K.genPriv],
  ['genPub', K.genPub],
  ['editedPriv', K.editedPriv],
  ['injectedPsk', K.injectedPsK],
  ['domain1', S.domain1],
  ['domain2', S.domain2],
  ['domain3', S.domain3],
  ['fullIpv6', S.fullIpv6],
  ['endpoint1', S.domain1 + ':51837'],
  ['endpoint2', S.endpoint2 + ':51999'],
  ['endpoint6', '[' + S.endpoint6 + ']:51823'],
  ['listenPort', '52888'],
  ['ip4', S.ip4],
  ['ip6', S.ip6],
  ['dns4', S.dns4],
  ['dns6', S.dns6],
  ['dnsExtra', S.dnsExtra],
  ['gw', S.gw],
  ['localSrc', S.localSrc],
  ['ssidNow', S.ssidNow],
  ['ssidHome', S.ssidHome],
  ['ssidOffice', S.ssidOffice],
  ['ssidSaved', S.ssidSaved],
  ['ssidManual', S.ssidManual],
  ['ssidLogOnly', S.ssidLogOnly],
  ['sim1', S.sim1],
  ['sim2', S.sim2]
];

async function leakLabels(scope = 'document') {
  return evalJS(`(() => {
    const pairs = ${JSON.stringify(sensitivePairs)};
    const root = ${scope === 'document' ? 'document.documentElement' : `document.getElementById(${JSON.stringify(scope)})`};
    if (!root) return ['missing-scope'];
    const html = root.innerHTML || '';
    const text = root.innerText || root.textContent || '';
    const attrs = [...root.querySelectorAll('*')]
      .flatMap((el) => [...el.attributes].map((a) => a.value))
      .join('\\n');
    return pairs
      .filter(([, value]) => value && (html.includes(value) || text.includes(value) || attrs.includes(value)))
      .map(([label]) => label);
  })()`);
}

async function allContainerState() {
  return evalJS(`(() => {
    const pairs = ${JSON.stringify(sensitivePairs)};
    const ids = ['overviewBody', 'autoBody', 'configView', 'keyResult', 'logPanelDiag', 'runtimeLogBox', 'dnsLogBox'];
    return ids.map((id) => {
      const el = document.getElementById(id);
      if (!el) return { id, missing: true, leaks: [], empty: true, textLength: 0, hasMask: false };
      const html = el.innerHTML || '';
      const text = el.innerText || el.textContent || '';
      const attrs = [...el.querySelectorAll('*')]
        .flatMap((child) => [...child.attributes].map((a) => a.value))
        .join('\\n');
      const leaks = pairs
        .filter(([, value]) => value && (html.includes(value) || text.includes(value) || attrs.includes(value)))
        .map(([label]) => label);
      return {
        id,
        missing: false,
        leaks,
        empty: html.trim() === '',
        textLength: text.trim().length,
        hasMask: text.includes('•')
      };
    });
  })()`);
}

async function checkNoLeaks(name, scope = 'document') {
  const labels = await leakLabels(scope);
  check(name, labels.length === 0, labels.join(','));
}

async function layoutInfo(label) {
  return evalJS(`(() => {
    const visible = (el) => {
      const cs = getComputedStyle(el);
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden';
    };
    const outside = [...document.querySelectorAll('body *')]
      .filter((el) => {
        if (!visible(el) || el.closest('.iface-bar')) return false;
        if (el.closest('.backdrop') && !el.closest('.backdrop.open')) return false;
        const r = el.getBoundingClientRect();
        return r.left < -1 || r.right > window.innerWidth + 1;
      })
      .slice(0, 6)
      .map((el) => (el.id ? '#' + el.id : el.tagName + '.' + String(el.className).split(' ')[0]));
    const targets = [...document.querySelectorAll('button, .switch, input[type="checkbox"], .radio-opt')]
      .filter((el) => visible(el) && (!el.closest('.backdrop') || el.closest('.backdrop.open')));
    const small = targets
      .map((el) => {
        const r = el.getBoundingClientRect();
        return { id: el.id || el.tagName, w: Math.round(r.width), h: Math.round(r.height) };
      })
      .filter((x) => x.h < 44 || x.w < 40)
      .slice(0, 6);
    return {
      label: ${JSON.stringify(label)},
      innerWidth: window.innerWidth,
      scrollWidth: document.documentElement.scrollWidth,
      overflowX: document.documentElement.scrollWidth > window.innerWidth + 1,
      outside,
      small
    };
  })()`);
}
async function checkLayout(label) {
  const info = await layoutInfo(label);
  check(
    'layout:' + label,
    !info.overflowX && info.outside.length === 0 && info.small.length === 0,
    JSON.stringify({ overflowX: info.overflowX, outside: info.outside, small: info.small })
  );
}

// 1. Default state: masking on, no persistent write, readable status/traffic.
await setLang('en');
await step('default-masked-state', async () => {
  const info = await evalJS(`(() => {
    const toggle = document.getElementById('redactionToggle');
    return {
      checked: toggle.checked,
      role: toggle.getAttribute('role'),
      ariaChecked: toggle.getAttribute('aria-checked'),
      inSettings: Boolean(toggle.closest('#settingsModal')),
      topbarHasPersistentSwitch: Boolean(document.querySelector('#privacyStrip input')),
      tempDisabled: document.getElementById('tempRevealBtn').disabled,
      mode: document.documentElement.dataset.redaction,
      stored: localStorage.getItem('wgksu_redact'),
      rx: document.getElementById('liveRx')?.textContent || '',
      tx: document.getElementById('liveTx')?.textContent || '',
      xfer: document.getElementById('peerXfer_0')?.textContent || '',
      status: document.getElementById('heroStatusTag')?.textContent || ''
    };
  })()`);
  const labels = await leakLabels();
  return (
    info.checked === true &&
    info.role === 'switch' &&
    info.ariaChecked === 'true' &&
    info.inSettings &&
    !info.topbarHasPersistentSwitch &&
    info.tempDisabled === false &&
    info.mode === 'masked' &&
    info.stored === null &&
    labels.length === 0 &&
    Boolean(info.rx && info.tx) &&
    !info.rx.includes('•') &&
    !info.tx.includes('•') &&
    !info.xfer.includes('•') &&
    info.status.includes('Running')
  );
});

await step('masked-all-tabs-and-logs', async () => {
  const leaks = [];
  for (const [name, fn] of [
    ['auto', async () => goTab('auto')],
    ['config', async () => goTab('config')],
    ['logs-diag', async () => { await goTab('logs'); await goLogTab('diag'); }],
    ['logs-runtime', async () => goLogTab('runtime')],
    ['logs-dns', async () => goLogTab('dns')]
  ]) {
    await fn();
    const labels = await leakLabels();
    if (labels.length) leaks.push(`${name}:${labels.join(',')}`);
  }
  await goTab('config');
  const configInfo = await evalJS(`({
    text: document.getElementById('configView').innerText,
    hasMask: document.getElementById('configView').innerText.includes('•')
  })`);
  await goTab('logs');
  await goLogTab('runtime');
  const runtimeInfo = await evalJS(`document.getElementById('runtimeLogBox').innerText`);
  await goLogTab('dns');
  const dnsInfo = await evalJS(`document.getElementById('dnsLogBox').innerText`);
  await goTab('overview');
  return (
    leaks.length === 0 &&
    configInfo.hasMask &&
    configInfo.text.includes('MTU = 1420') &&
    configInfo.text.includes('PersistentKeepalive = 25') &&
    runtimeInfo.includes('Interface wg0 is up') &&
    runtimeInfo.includes('Traffic summary bytes=123456') &&
    runtimeInfo.includes('10:00:01') &&
    runtimeInfo.includes('•') &&
    dnsInfo.includes('10:00:05') &&
    dnsInfo.includes('•')
  );
});

// 2. Masked copy is guarded; temporary reveal is memory-only.
await step('masked-config-copy-does-not-leak-keys', async () => {
  await goTab('config');
  await evalJS(`window.__COPIED__ = []`);
  await evalJS(`document.getElementById('copyConfigBtn').click()`);
  await sleep(120);
  const copied = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
  await goTab('overview');
  return copied.includes('•') && !copied.includes(K.ifacePriv) && !copied.includes(K.peer1Psk);
});

await step('temporary-reveal-scope-and-reset', async () => {
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const revealed = await evalJS(`({
    text: document.getElementById('overviewBody').innerText,
    html: document.getElementById('overviewBody').innerHTML,
    toggleChecked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed')
  })`);
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const hiddenLabels = await leakLabels('overviewBody');

  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await openSettings();
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const afterOpen = await leakLabels('overviewBody');
  await closeSettings();

  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await navigate();
  const afterReload = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    checked: document.getElementById('redactionToggle').checked,
    pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed')
  })`);
  const reloadLabels = await leakLabels('overviewBody');
  return (
    revealed.toggleChecked === true &&
    revealed.stored === null &&
    revealed.pressed === 'true' &&
    revealed.text.includes(S.domain1) &&
    revealed.text.includes(S.ip4) &&
    revealed.html.includes(K.ifacePub) &&
    hiddenLabels.length === 0 &&
    afterOpen.length === 0 &&
    afterReload.mode === 'masked' &&
    afterReload.checked === true &&
    afterReload.pressed === 'false' &&
    reloadLabels.length === 0
  );
});

// 3. Persistent preference: explicit off survives reload; temporary state does not.
await step('settings-persistent-off-survives-reload', async () => {
  await openSettings();
  await evalJS(
    `document.getElementById('redactionToggle').scrollIntoView({ block: 'center' })`
  );
  await sleep(80);
  const visible = await evalJS(`(() => {
    const r = document.getElementById('redactionToggle').getBoundingClientRect();
    const m = document.querySelector('#settingsModal .modal').getBoundingClientRect();
    return r.width >= 40 && r.height >= 44 && r.top >= m.top && r.bottom <= m.bottom;
  })()`);
  await evalJS(`document.getElementById('redactionToggle').focus()`);
  await cdp('Input.dispatchKeyEvent', {
    type: 'keyDown',
    key: ' ',
    code: 'Space',
    windowsVirtualKeyCode: 32
  });
  await cdp('Input.dispatchKeyEvent', {
    type: 'keyUp',
    key: ' ',
    code: 'Space',
    windowsVirtualKeyCode: 32
  });
  await waitFor(
    `document.getElementById('redactionToggle').checked === false && localStorage.getItem('wgksu_redact') === '0'`
  );
  const offModal = await evalJS(`({
    notice: document.getElementById('redactOffNotice').textContent,
    noticeShown: getComputedStyle(document.getElementById('redactOffNotice')).display !== 'none',
    tempDisabled: document.getElementById('tempRevealBtn').disabled,
    ariaChecked: document.getElementById('redactionToggle').getAttribute('aria-checked')
  })`);
  await closeSettings();
  await waitFor(`document.documentElement.dataset.redaction === 'unmasked'`);
  const offText = await evalJS(`document.getElementById('overviewBody').innerText`);
  const offHtml = await evalJS(`document.getElementById('overviewBody').innerHTML`);
  await navigate();
  const afterReload = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    mode: document.documentElement.dataset.redaction,
    tempDisabled: document.getElementById('tempRevealBtn').disabled,
    toast: document.getElementById('toast').textContent,
    text: document.getElementById('overviewBody').innerText,
    html: document.getElementById('overviewBody').innerHTML
  })`);
  await goTab('config');
  const configText = await evalJS(`document.getElementById('configView').innerText`);
  await goTab('overview');
  const bad = [];
  if (!visible) bad.push('toggle-visible');
  if (!offModal.noticeShown) bad.push('notice-hidden');
  if (!offModal.notice.toLowerCase().includes('plain text')) bad.push('notice-text');
  if (offModal.tempDisabled !== true) bad.push('temp-not-disabled');
  if (offModal.ariaChecked !== 'false') bad.push('aria-checked');
  if (!offText.includes(S.domain1)) bad.push('off-domain');
  if (!offText.includes(S.ip4)) bad.push('off-ip');
  if (!offHtml.includes(K.ifacePub)) bad.push('off-pub');
  if (afterReload.checked !== false) bad.push('reload-checked');
  if (afterReload.stored !== '0') bad.push('reload-stored');
  if (afterReload.mode !== 'unmasked') bad.push('reload-mode');
  if (afterReload.tempDisabled !== true) bad.push('reload-temp-disabled');
  if (afterReload.toast !== '') bad.push('reload-toast');
  if (!afterReload.text.includes(S.domain1)) bad.push('reload-domain');
  if (!afterReload.html.includes(K.ifacePub)) bad.push('reload-pub');
  if (!configText.includes(K.ifacePriv)) bad.push('config-priv');
  if (!configText.includes(K.peer1Psk)) bad.push('config-psk');
  return bad.length ? bad.join(',') : true;
});

await step('settings-reenable-persists-masking', async () => {
  await setPersistentRedaction(true);
  const on = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    mode: document.documentElement.dataset.redaction
  })`);
  await navigate();
  const reloaded = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    mode: document.documentElement.dataset.redaction
  })`);
  const labels = await leakLabels();
  return (
    on.checked === true &&
    on.stored === '1' &&
    on.mode === 'masked' &&
    reloaded.checked === true &&
    reloaded.stored === '1' &&
    reloaded.mode === 'masked' &&
    labels.length === 0
  );
});

// 4. Storage failure / invalid values always fail closed.
await step('invalid-and-missing-storage-defaults-masked', async () => {
  await evalJS(`localStorage.setItem('wgksu_redact', 'garbage')`);
  await navigate();
  const invalid = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    mode: document.documentElement.dataset.redaction,
    raw: localStorage.getItem('wgksu_redact')
  })`);
  const invalidLabels = await leakLabels();
  await evalJS(`localStorage.removeItem('wgksu_redact')`);
  await navigate();
  const missing = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    mode: document.documentElement.dataset.redaction,
    raw: localStorage.getItem('wgksu_redact')
  })`);
  const missingLabels = await leakLabels();
  return (
    invalid.checked === true &&
    invalid.mode === 'masked' &&
    invalid.raw === 'garbage' &&
    invalidLabels.length === 0 &&
    missing.checked === true &&
    missing.mode === 'masked' &&
    missing.raw === null &&
    missingLabels.length === 0
  );
});

await step('storage-read-and-write-errors-fail-closed', async () => {
  await evalJS(`localStorage.setItem('wgksu_redact', '0')`);
  const injected = await cdp('Page.addScriptToEvaluateOnNewDocument', {
    source: `(() => {
      const proto = Storage.prototype;
      const original = proto.getItem;
      window.__wgksuOrigGetItem = original;
      proto.getItem = function(key) {
        if (key === 'wgksu_redact') throw new Error('synthetic storage read failure');
        return original.call(this, key);
      };
    })();`
  });
  await navigate();
  const readThrow = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    mode: document.documentElement.dataset.redaction,
    underlying: window.__wgksuOrigGetItem.call(localStorage, 'wgksu_redact')
  })`);
  const readLabels = await leakLabels();
  await evalJS(`Storage.prototype.getItem = window.__wgksuOrigGetItem; delete window.__wgksuOrigGetItem;`);
  await cdp('Page.removeScriptToEvaluateOnNewDocument', { identifier: injected.identifier });
  await evalJS(`localStorage.setItem('wgksu_redact', '1')`);
  await navigate();
  await openSettings();
  await evalJS(`(() => {
    const proto = Storage.prototype;
    window.__wgksuOrigSetItem = proto.setItem;
    proto.setItem = function(key, value) {
      if (key === 'wgksu_redact') throw new Error('synthetic storage write failure');
      return window.__wgksuOrigSetItem.call(this, key, value);
    };
  })()`);
  await evalJS(`document.getElementById('redactionToggle').click()`);
  await sleep(150);
  const writeThrow = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    toast: document.getElementById('toast').textContent
  })`);
  await evalJS(`Storage.prototype.setItem = window.__wgksuOrigSetItem; delete window.__wgksuOrigSetItem;`);
  await closeSettings();
  const after = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    stored: localStorage.getItem('wgksu_redact')
  })`);
  return (
    readThrow.checked === true &&
    readThrow.mode === 'masked' &&
    readThrow.underlying === '0' &&
    readLabels.length === 0 &&
    writeThrow.checked === true &&
    writeThrow.stored === '1' &&
    writeThrow.toast.toLowerCase().includes('local storage') &&
    after.mode === 'masked' &&
    after.stored === '1'
  );
});

// 5. Config preview vs real editor, mask-write guard, real save path.
await step('config-preview-editor-and-save-integrity', async () => {
  await ensureMasked();
  await goTab('config');
  await evalJS(`document.getElementById('toggleSecretBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const revealedConfig = await evalJS(`document.getElementById('configView').innerText`);
  await evalJS(`document.getElementById('editConfigBtn').click()`);
  await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
  await sleep(100);
  const editState = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    value: document.getElementById('configEditor').value,
    bannerShown: getComputedStyle(document.getElementById('editorModeBanner')).display !== 'none',
    tempDisabled: document.getElementById('tempRevealBtn').disabled
  })`);
  const rawValue = editState.value;

  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ed.value.replace(/^PrivateKey[ \\t]*=.*$/m, 'PrivateKey = ••••••••••••');
    ed.dispatchEvent(new Event('input', { bubbles: true }));
  })()`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  await evalJS(`document.getElementById('saveConfigBtn').click()`);
  await sleep(250);
  const maskedTry = await evalJS(`({
    writes: window.__MOCK_STATE__.writeEvents.length,
    validation: document.getElementById('editorValidation').textContent,
    stillEditing: document.getElementById('configEditWrap').style.display !== 'none'
  })`);

  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ${JSON.stringify(rawValue)}
      .replace(${JSON.stringify(K.ifacePriv)}, ${JSON.stringify(K.editedPriv)})
      .replace(${JSON.stringify(S.domain1 + ':51837')}, '198.51.100.99:51820');
    ed.dispatchEvent(new Event('input', { bubbles: true }));
  })()`);
  await evalJS(`document.getElementById('saveConfigBtn').click()`);
  await waitFor(`window.__MOCK_STATE__.writeEvents.length > ${writesBefore}`, 6000);
  await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`, 6000);
  await sleep(250);
  const saved = await evalJS(`(() => {
    const writes = window.__MOCK_STATE__.writeEvents;
    const last = writes[writes.length - 1];
    return {
      content: last ? last.content : '',
      preview: document.getElementById('configView').innerText,
      editorValue: document.getElementById('configEditor').value
    };
  })()`);
  await goTab('overview');
  return (
    revealedConfig.includes(K.ifacePriv) &&
    revealedConfig.includes(S.domain1) &&
    editState.mode === 'masked' &&
    editState.bannerShown &&
    editState.tempDisabled === true &&
    rawValue.includes(K.ifacePriv) &&
    rawValue.includes(K.peer1Psk) &&
    !rawValue.includes('•') &&
    maskedTry.writes === writesBefore &&
    maskedTry.stillEditing &&
    Boolean(maskedTry.validation) &&
    saved.content.includes(K.editedPriv) &&
    saved.content.includes('198.51.100.99:51820') &&
    !saved.content.includes('•') &&
    saved.preview.includes('•') &&
    !saved.preview.includes(K.editedPriv) &&
    !saved.preview.includes('198.51.100.99') &&
    saved.editorValue === ''
  );
});

await step('save-and-restart-writes-real-values-and-masks-preview', async () => {
  await goTab('config');
  await evalJS(`document.getElementById('editConfigBtn').click()`);
  await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ed.value.replace(/^PresharedKey[ \\t]*=.*$/m, 'PresharedKey = ' + ${JSON.stringify(K.injectedPsK)});
    ed.dispatchEvent(new Event('input', { bubbles: true }));
  })()`);
  await evalJS(`document.getElementById('saveRestartBtn').click()`);
  await waitFor(`window.__MOCK_STATE__.writeEvents.length > ${writesBefore}`, 6000);
  await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`, 6000);
  await sleep(250);
  const result = await evalJS(`(() => {
    const writes = window.__MOCK_STATE__.writeEvents;
    const last = writes[writes.length - 1];
    const restarted = window.__MOCK_STATE__.execCalls.some((c) => c.includes("restart 'wg0'"));
    return {
      content: last ? last.content : '',
      preview: document.getElementById('configView').innerText,
      restarted
    };
  })()`);
  await goTab('overview');
  return (
    result.content.includes(K.injectedPsK) &&
    !result.content.includes('•') &&
    result.preview.includes('•') &&
    !result.preview.includes(K.injectedPsK) &&
    result.restarted
  );
});

await step('keypair-generation-masked-until-temporary-reveal', async () => {
  await goTab('config');
  await ensureMasked();
  await evalJS(`document.getElementById('genKeyBtn').click()`);
  await waitFor(`document.getElementById('keyResult').style.display !== 'none'`, 6000);
  const masked = await evalJS(`({
    priv: document.getElementById('keyPriv').textContent,
    pub: document.getElementById('keyPub').textContent
  })`);
  await evalJS(`document.getElementById('keyRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const revealed = await evalJS(`({
    priv: document.getElementById('keyPriv').textContent,
    pub: document.getElementById('keyPub').textContent,
    toggleChecked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact')
  })`);
  await evalJS(`document.getElementById('keyRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  await goTab('overview');
  return (
    masked.priv.includes('•') &&
    masked.pub.includes('•') &&
    !masked.priv.includes(K.genPriv) &&
    revealed.priv === K.genPriv &&
    revealed.pub === K.genPub &&
    revealed.toggleChecked === true &&
    revealed.stored === '1'
  );
});

await step('masked-copy-diag-is-redacted', async () => {
  await ensureMasked();
  await goTab('logs');
  await goLogTab('diag');
  await evalJS(`window.__COPIED__ = []`);
  await evalJS(`document.querySelector('[data-copy-diag]').click()`);
  await sleep(150);
  const copied = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
  const leaks = sensitivePairs
    .filter(([, value]) => copied.includes(value))
    .map(([label]) => label);
  await goTab('overview');
  return (
    copied.includes('Interface:') &&
    copied.includes('•') &&
    leaks.length === 0
  );
});

await step('error-toast-redacts-keys-and-endpoints', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`window.__MOCK_STATE__.failNext = {
    match: "wgksu' restart 'wg0'",
    stderr: 'synthetic restart failure PrivateKey = ' + ${JSON.stringify(K.ifacePriv)} +
      ' Endpoint=' + ${JSON.stringify(S.domain1)} + ':51837'
  }`);
  await evalJS(`document.querySelector('[data-ctrl="restart"]').click()`);
  await waitFor(
    `document.getElementById('toast').classList.contains('show') && document.getElementById('toast').textContent.length > 0`,
    7000
  );
  await sleep(100);
  const toastInfo = await evalJS(`({
    text: document.getElementById('toast').textContent,
    className: document.getElementById('toast').className
  })`);
  const leaks = sensitivePairs
    .filter(([, value]) => toastInfo.text.includes(value))
    .map(([label]) => label);
  await navigate();
  return (
    toastInfo.className.includes('error') &&
    toastInfo.text.includes('•') &&
    leaks.length === 0
  );
});

await step('ssid-html-is-escaped-and-saved-raw', async () => {
  await ensureMasked();
  await goTab('auto');
  const payload = '"><img src=x onerror=window.__XSS_RAN__=1>';
  await evalJS(`(() => {
    const input = document.getElementById('ssidInput');
    input.value = ${JSON.stringify(payload)};
    document.getElementById('addSsidBtn').click();
  })()`);
  await sleep(100);
  await evalJS(`document.getElementById('saveAutoBtn').click()`);
  await waitFor(
    `window.__MOCK_STATE__.files['/data/adb/wireguard/autotunnel.wg0.ssids'].includes('onerror=window.__XSS_RAN__=1>')`,
    7000
  );
  await sleep(150);
  const result = await evalJS(`({
    ran: Boolean(window.__XSS_RAN__),
    images: document.querySelectorAll('#autoBody img').length,
    file: window.__MOCK_STATE__.files['/data/adb/wireguard/autotunnel.wg0.ssids'],
    html: document.getElementById('autoBody').innerHTML
  })`);
  await navigate();
  return (
    result.ran === false &&
    result.images === 0 &&
    result.file.includes(payload) &&
    !result.file.includes('&quot;') &&
    !result.html.includes('onerror=window.__XSS_RAN__=1')
  );
});

await step('hidden-panels-have-no-plaintext-after-tab-switch', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const positiveMain = await leakLabels('overviewBody');
  await goTab('config');
  const hiddenMain = await leakLabels('overviewBody');
  const modeMain = await evalJS(`document.documentElement.dataset.redaction`);

  await goTab('overview');
  await goTab('logs');
  await goLogTab('runtime');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const positiveLog = await leakLabels('runtimeLogBox');
  await goLogTab('dns');
  const hiddenLog = await leakLabels('runtimeLogBox');
  const modeLog = await evalJS(`document.documentElement.dataset.redaction`);
  await goTab('overview');
  return (
    positiveMain.length > 0 &&
    hiddenMain.length === 0 &&
    modeMain === 'masked' &&
    positiveLog.length > 0 &&
    hiddenLog.length === 0 &&
    modeLog === 'masked'
  );
});

await step('persistent-off-browse-then-reenable-clears-hidden-panels', async () => {
  await ensureMasked();
  await setPersistentRedaction(false);
  await goTab('overview');
  const offOverview = await leakLabels('overviewBody');
  await goTab('auto');
  const offAuto = await leakLabels('autoBody');
  await goTab('config');
  const offConfig = await leakLabels('configView');
  await goTab('logs');
  await goLogTab('diag');
  const offDiag = await leakLabels('logPanelDiag');
  await goLogTab('runtime');
  const offRuntime = await leakLabels('runtimeLogBox');
  await goLogTab('dns');
  const offDns = await leakLabels('dnsLogBox');
  const offPositive = [offOverview, offAuto, offConfig, offDiag, offRuntime, offDns]
    .every((labels) => labels.length > 0);

  await setPersistentRedaction(true);
  const immediately = await allContainerState();
  const immediateLeaks = immediately.flatMap((entry) =>
    entry.leaks.map((label) => `${entry.id}:${label}`)
  );

  const reentries = [];
  async function inspectReentry(id) {
    const labels = await leakLabels(id);
    const info = await evalJS(`(() => {
      const el = document.getElementById(${JSON.stringify(id)});
      const text = el ? el.innerText : '';
      return { length: text.trim().length, mask: text.includes('•') };
    })()`);
    reentries.push({ id, leaks: labels, length: info.length, mask: info.mask });
  }
  await goTab('overview');
  await inspectReentry('overviewBody');
  await goTab('auto');
  await inspectReentry('autoBody');
  await goTab('config');
  await inspectReentry('configView');
  await goTab('logs');
  await goLogTab('diag');
  await inspectReentry('logPanelDiag');
  await goLogTab('runtime');
  await inspectReentry('runtimeLogBox');
  await goLogTab('dns');
  await inspectReentry('dnsLogBox');
  await goTab('overview');
  const reentryBad = reentries
    .filter((entry) => entry.leaks.length > 0 || entry.length === 0 || !entry.mask)
    .map((entry) => entry.id);
  return offPositive && immediateLeaks.length === 0 && reentryBad.length === 0;
});

await step('visibilitychange-and-pagehide-remask-immediately', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await evalJS(`(() => {
    Object.defineProperty(document, 'hidden', { configurable: true, value: true });
    document.dispatchEvent(new Event('visibilitychange'));
  })()`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const hiddenState = await evalJS(`({
    backgrounded: document.documentElement.classList.contains('privacy-backgrounded'),
    mode: document.documentElement.dataset.redaction
  })`);
  const hiddenLeaks = await leakLabels('overviewBody');
  await evalJS(`(() => {
    delete document.hidden;
    document.dispatchEvent(new Event('visibilitychange'));
  })()`);
  await waitFor(`!document.documentElement.classList.contains('privacy-backgrounded')`);
  await sleep(100);

  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await evalJS(`window.dispatchEvent(new Event('pagehide'))`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const pagehideState = await evalJS(`({
    backgrounded: document.documentElement.classList.contains('privacy-backgrounded'),
    mode: document.documentElement.dataset.redaction
  })`);
  const pagehideLeaks = await leakLabels('overviewBody');
  await evalJS(`window.dispatchEvent(new Event('pageshow'))`);
  await waitFor(`!document.documentElement.classList.contains('privacy-backgrounded')`);
  return (
    hiddenState.backgrounded &&
    hiddenState.mode === 'masked' &&
    hiddenLeaks.length === 0 &&
    pagehideState.backgrounded &&
    pagehideState.mode === 'masked' &&
    pagehideLeaks.length === 0
  );
});

await step('temporary-reveal-auto-hides-after-about-30s', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`window.__WGKSU_TIMER_TRACE__ = []`);
  const startState = await evalJS(`({
    date: Date.now(),
    perf: performance.now(),
    hidden: document.hidden,
    visibility: document.visibilityState,
    mode: document.documentElement.dataset.redaction
  })`);
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const positive = await leakLabels('overviewBody');
  await sleep(29000);
  const midState = await evalJS(`({
    date: Date.now(),
    perf: performance.now(),
    hidden: document.hidden,
    visibility: document.visibilityState,
    mode: document.documentElement.dataset.redaction
  })`);
  let masked = false;
  try {
    await waitFor(`document.documentElement.dataset.redaction === 'masked'`, 4000);
    masked = true;
  } catch {}
  const after = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed'),
    date: Date.now(),
    perf: performance.now(),
    hidden: document.hidden,
    visibility: document.visibilityState,
    timerTrace: window.__WGKSU_TIMER_TRACE__ || []
  })`);
  const longTimers = (after.timerTrace || []).filter((entry) => entry.delay >= 30000);
  const longTimer = longTimers.slice(-1)[0];
  const timerOk = Boolean(
    longTimer &&
      longTimers.length === 1 &&
      longTimer.firedDate !== null &&
      longTimer.clearedDate === null &&
      longTimer.firedPerf - longTimer.scheduledPerf >= 29000 &&
      longTimer.firedPerf - longTimer.scheduledPerf <= 35000
  );
  let timerClassification = 'ok';
  if (!longTimer) timerClassification = 'no-long-timer-recorded';
  else if (longTimer.firedDate !== null && after.mode === 'temp') {
    timerClassification = 'fired-but-still-temp';
  } else if (longTimers.length > 1 || longTimer.clearedDate !== null) {
    timerClassification = 'cleared-or-rescheduled';
  } else if (longTimer.firedDate === null) timerClassification = 'not-fired';
  else if (after.mode !== 'masked') timerClassification = 'fired-but-not-masked';

  if (
    !masked ||
    midState.mode !== 'temp' ||
    !timerOk ||
    positive.length === 0 ||
    after.mode !== 'masked'
  ) {
    const diag = {
      startState,
      midState,
      after,
      timerOk,
      timerClassification,
      positiveCount: positive.length
    };
    const diagPath = path.join(os.tmpdir(), `wgksu-runtime-30s-${process.pid}.json`);
    fs.writeFileSync(diagPath, JSON.stringify(diag, null, 2) + '\n');
    if (timerClassification === 'fired-but-still-temp') {
      console.error('PRODUCT_TIMER_ISSUE: 30s timer fired but redaction stayed temp:', JSON.stringify(diag));
    } else {
      console.error('30s auto-hide timeout diagnostics:', JSON.stringify(diag));
    }
    return `30s timeout (${timerClassification}); diagnostics=${diagPath}`;
  }
  const leaks = await leakLabels('overviewBody');
  return (
    positive.length > 0 &&
    midState.mode === 'temp' &&
    timerOk &&
    after.mode === 'masked' &&
    after.checked === true &&
    after.stored === '1' &&
    after.pressed === 'false' &&
    leaks.length === 0
  );
});

// 6. Commands and saved content are independent of masking.
await step('command-invariance-and-no-mask-in-exec', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`document.getElementById('refreshBtn').click()`);
  await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
  await sleep(120);
  const maskedCmd = await evalJS(
    `window.__MOCK_STATE__.execCalls.filter((c) => c.includes('===WGKSU_SEC:IFACES===')).slice(-1)[0] || ''`
  );
  await setPersistentRedaction(false);
  await evalJS(`document.getElementById('refreshBtn').click()`);
  await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
  await sleep(120);
  const unmaskedCmd = await evalJS(
    `window.__MOCK_STATE__.execCalls.filter((c) => c.includes('===WGKSU_SEC:IFACES===')).slice(-1)[0] || ''`
  );
  await setPersistentRedaction(true);
  const maskInExec = await evalJS(
    `window.__MOCK_STATE__.execCalls.some((c) => c.includes('•') || c.includes('●'))`
  );
  const maskInWrites = await evalJS(
    `window.__MOCK_STATE__.writeEvents.some((w) => w.content.includes('•') || w.content.includes('●'))`
  );
  return (
    Boolean(maskedCmd) &&
    maskedCmd === unmaskedCmd &&
    maskedCmd.includes('net-info') &&
    maskedCmd.includes('dns-status') &&
    maskedCmd.includes('dump') &&
    !maskInExec &&
    !maskInWrites
  );
});

// 7. Responsive layout matrix (360 / 412 / 1280 x en / zh-CN / ru).
await step('responsive-layout-matrix', async () => {
  await ensureMasked();
  for (const [width, height, mobile] of [
    [360, 800, true],
    [412, 915, true],
    [1280, 800, false]
  ]) {
    await setViewport(width, height, mobile);
    for (const loc of ['en', 'zh-CN', 'ru']) {
      await setLang(loc);
      await goTab('overview', mobile);
      await checkLayout(`${width}-${loc}-overview`);
      await openSettings();
      await checkLayout(`${width}-${loc}-settings`);
      await closeSettings();
    }
    if (width === 360) {
      await setLang('en');
      for (const tab of ['auto', 'config', 'logs']) {
        await goTab(tab, true);
        await checkLayout(`${width}-${tab}`);
      }
      await goTab('overview', true);
    }
  }
  await setViewport(360, 800, true);
  await setLang('en');
  await goTab('overview', true);
  return true;
});

await step('no-console-errors-and-callbacks-cleaned', async () => {
  await sleep(250);
  const left = await evalJS(
    `Object.keys(window).filter((k) => k.startsWith('wgksu_cb_')).length`
  );
  return (
    consoleErrors.length === 0 &&
    exceptions.length === 0 &&
    logErrors.length === 0 &&
    left === 0
  );
});

const summary = {
  passed: passed.length,
  failed: failed.length,
  failures: failed,
  consoleErrors: consoleErrors.length,
  exceptions: exceptions.length,
  logErrors: logErrors.length
};
console.log(JSON.stringify(summary, null, 2));

ws.close();
chrome.kill('SIGKILL');
server.close();
try {
  fs.rmSync(userDataDir, { recursive: true, force: true });
} catch {}
process.exit(failed.length === 0 ? 0 : 1);
