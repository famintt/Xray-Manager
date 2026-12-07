'use strict';
(async function main() {
// Execute the real inline application in a minimal DOM; never execute its SSH output.
const assert = (await import('node:assert/strict')).default;
const fs = await import('node:fs');
const path = await import('node:path');
const vm = await import('node:vm');
const html = fs.readFileSync(path.join(path.dirname(path.resolve(process.argv[1])), '..', 'interface', 'index.html'), 'utf8');
const scriptMatch = html.match(/<script>([\s\S]*?)<\/script>/);
assert(scriptMatch, 'inline application script exists');
let checks = 0;
function check(test, message) { assert(test, message); checks += 1; }
function attrs(text) {
  const out = {};
  for (const m of text.matchAll(/([\w-]+)(?:="([^"]*)")?/g)) out[m[1]] = m[2] === undefined ? true : m[2];
  return out;
}
class Element {
  constructor(attributes = {}) {
    this.attributes = attributes; this.value = attributes.value || ''; this.disabled = !!attributes.disabled;
    this.checked = !!attributes.checked; this.style = {}; this.children = []; this.textContent = ''; this.events = {};
    const classes = new Set();
    this.classList = { toggle(k, on) { if (on) classes.add(k); else classes.delete(k); }, contains(k) { return classes.has(k); } };
    this.parentNode = { insertBefore() {} };
  }
  addEventListener(event, callback) { this.events[event] = callback; }
  appendChild(child) { this.children.push(child); return child; }
  getAttribute(key) { return this.attributes[key] || null; }
  setAttribute(key, value) { this.attributes[key] = value; }
  closest() { return null; }
  select() {}
  remove() {}
}
const elements = new Map();
for (const tag of html.matchAll(/<(input|select|textarea|button|div|span|section)[^>]*\bid="[^"]+"[^>]*>/g)) {
  const a = attrs(tag[0]);
  elements.set(a.id, new Element(a));
}
for (const select of html.matchAll(/<select\b([^>]*)>([\s\S]*?)<\/select>/g)) {
  const a = attrs(select[1]); if (!a.id) continue;
  const options = [...select[2].matchAll(/<option\b([^>]*)>/g)].map(m => attrs(m[1]));
  const selected = options.find(o => o.selected) || options[0];
  elements.get(a.id).value = selected ? String(selected.value || '') : '';
}
const document = {
  body: new Element(), events: {}, getElementById(id) { return elements.get(id) || null; },
  createElement() { return new Element(); }, querySelectorAll() { return []; },
  addEventListener(event, fn) { this.events[event] = fn; }, execCommand() { return true; }
};
const clipboard = { text: '', async writeText(t) { this.text = t; } };
let allowReplace = false;
const context = { document, navigator: { clipboard }, window: { confirm() { return allowReplace; } }, location: { reload() {} },
  localStorage: { getItem() { return null; }, setItem() {} }, URL, Uint8Array, console,
  setTimeout() { return 0; }, clearTimeout() {}, btoa(s) { return Buffer.from(s, 'binary').toString('base64'); }, unescape, encodeURIComponent };
context.globalThis = context;
const instrumented = scriptMatch[1].replace(/\}\)\(\);\s*$/, 'globalThis.__xm = {buildSbm, regen, val, qv, normalizeSubBase, parseBashAssignments, applyCommandText, validateForm};\n})();');
vm.runInNewContext(instrumented, context, { filename: 'interface/index.html' });
const api = context.__xm;
check(!!api, 'application initialized and test interface attached');
const el = id => { const found = elements.get(id); assert(found, id); return found; };
const set = (id, value) => { el(id).value = value; };
const command = () => { api.regen(); return api.buildSbm(); };
const has = (s, key) => new RegExp('(?:^|\\s)' + key + '=').test(s);
set('cmd-form', 'xm');
check(!has(command(), 'net_tune'), 'default tuning emits no opt-in');
set('advanced-net', 'on');
check(el('net_tune').value === '0', 'tuning selector defaults off');
check(!has(command(), 'net_tune'), 'expanded advanced settings remain off');
set('net_tune', '1'); check(has(command(), 'net_tune'), 'explicit tuning opt-in emitted');
set('advanced-net', ''); check(!has(command(), 'net_tune'), 'hidden advanced tuning excluded');
set('otpt', '24444');
check(has(command(), 'otpt') && !has(command(), 'ot_name') && !has(command(), 'ot_quic_window'), 'Otter defaults emit only the selected port');
set('ot_name', 'Edge 节点 #1'); set('ot_quic_window', 'high');
const otterCommand = command();
check(otterCommand.includes("ot_name='Edge 节点 #1'") && otterCommand.includes("ot_quic_window='high'"), 'Otter display name and high QUIC profile serialize safely');
set('otpt', '');
const withoutOtter = command();
check(!has(withoutOtter, 'ot_name') && !has(withoutOtter, 'ot_quic_window'), 'Otter options stay out when Otter is disabled');
set('otpt', '24444');

set('advanced-net', 'on'); set('tupt', '10443');
check(command().includes('tuic_zero_rtt=0'), 'TUIC explicit default disables saved early data');
set('tuic_zero_rtt', '1');
check(command().includes('tuic_zero_rtt=1'), 'TUIC explicit early-data opt-in emitted');
set('tuic_zero_rtt', '0');
check(command().includes('tuic_zero_rtt=0'), 'TUIC early-data opt-in can be disabled again');
set('tupt', ''); check(!has(command(), 'tuic_zero_rtt'), 'TUIC option excluded without TUIC');
set('tupt', '10443'); set('advanced-net', '');
check(!has(command(), 'tuic_zero_rtt'), 'hidden advanced options exclude early data');
set('tupt', '');

set('ws-mode', 'cdn'); set('wspt', '2083'); set('xwpt', '2084'); set('gwpt', '2085');
set('cdn_host', 'cdn.example'); set('ws_cdn_sni', 'sni.example'); set('ws_cert_mode', 'custom');
set('ws_cert_content', '-----BEGIN CERTIFICATE-----\nFAKE\n-----END CERTIFICATE-----');
set('ws_key_content', '-----BEGIN PRIVATE KEY-----\nFAKE\n-----END PRIVATE KEY-----');
let s = command();
for (const key of ['wspt', 'xwpt', 'gwpt', 'cdn_host', 'cert_b64', 'key_b64']) check(has(s, key), 'enabled CDN emits ' + key);
set('ws-mode', ''); s = command();
for (const id of ['wspt', 'xwpt', 'gwpt', 'cdn_host', 'ws_cert_content', 'ws_key_content']) check(el(id).disabled, 'CDN off disables ' + id);
for (const key of ['wspt', 'xwpt', 'gwpt', 'cdn_host', 'ws_sni', 'xw_sni', 'gw_sni', 'cert', 'cert_b64', 'key_b64']) check(!has(s, key), 'CDN off removes ' + key);
el('wspt').disabled = false; check(!has(api.buildSbm(), 'wspt'), 'build gate protects against stale DOM disabled state');
set('ws-mode', 'cdn'); check(has(command(), 'wspt'), 'off/on restores retained CDN input');
set('ws-mode', ''); command();

set('argo', 'vlpt'); set('argo-tunnel-mode', 'token'); set('argo_pt', '9001'); set('agn', 'fixed.example'); set('agk', "AbC'dEf");
s = command();
for (const key of ['argo', 'argo_pt', 'endpoint_domain', 'argo_token', 'argo_mode']) check(has(s, key), 'fixed Argo emits ' + key);
check(s.includes("argo_token='AbC'\\''dEf'"), 'single quote shell escaping preserved');
set('argo-tunnel-mode', 'temp'); s = command();
for (const key of ['endpoint_domain', 'argo_token', 'argo_mode']) check(!has(s, key), 'fixed to temp excludes ' + key);
check(el('agn').disabled && el('agk').disabled, 'temporary mode disables fixed credentials');
set('argo', ''); s = command();
for (const id of ['argo_pt', 'argo_transport', 'argo_cdn_host', 'argo_cdn_port', 'argo-tunnel-mode', 'agn', 'agk']) check(el(id).disabled, 'Argo off disables ' + id);
for (const key of ['argo', 'argo_pt', 'argo_transport', 'argo_cdn_host', 'argo_cdn_port', 'endpoint_domain', 'argo_token', 'argo_mode']) check(!has(s, key), 'Argo off excludes ' + key);
el('agn').disabled = false; check(!has(api.buildSbm(), 'endpoint_domain'), 'Argo build gate protects against stale DOM state');
set('argo', 'vlpt'); set('argo-tunnel-mode', 'token'); check(has(command(), 'argo_token'), 'off/on restores fixed Argo values');
set('argo', ''); command();

set('sub-mode', 'on'); set('sub-domain', 'worker.example'); set('sub-token', 'LeGaCy');
set('sub-report-token', 'WrItE'); set('sub-read-token', 'ReAd'); s = command();
check(s.includes("sub_report_token='WrItE'"), 'report token casing preserved');
check(s.includes("sub_read_token='ReAd'"), 'read token casing preserved');
check(s.includes("sub_domain='https://worker.example'"), 'HTTPS default added');
set('sub-mode', 'substore'); s = command();
check(el('sub-report-token').disabled && el('sub-read-token').disabled, 'store mode disables worker split tokens');
check(!has(s, 'sub_report_token') && !has(s, 'sub_read_token'), 'store excludes stale worker credentials');
check(!el('sub-shared').checked, 'shared backend writes default off');
set('sub-mode', ''); s = command();
for (const key of ['sub', 'sub_domain', 'sub_token', 'sub_mode', 'sub_report_token', 'sub_read_token']) check(!has(s, key), 'subscription off excludes ' + key);

for (const bad of ['http://example.com', 'https://user:pass@example.com', 'https://example.com?x=y', 'https://example.com#x', 'https://example.com:', 'https://example.com:65536', 'https://bad..example', 'https://example.com/../x', 'https://example.com/%2fadmin', 'https://example.com/%', 'https://127.00.0.1', 'https://[:::1]', 'https://exam\tple.com', 'https://example.com\n']) {
  check(api.normalizeSubBase(bad) === '', 'frontend rejects invalid address ' + JSON.stringify(bad));
}
check(api.normalizeSubBase('https://[2001:db8::1]:8443/base/') === 'https://[2001:db8::1]:8443/base', 'frontend accepts IPv6 base');
set('sub-mode', 'on'); set('sub-domain', 'http://example.com');
check(command().startsWith('#'), 'invalid subscription address does not produce runnable command');
check(el('copy').disabled, 'invalid URL disables copy');
set('sub-domain', 'https://worker.example'); check(!command().startsWith('#') && !el('copy').disabled, 'fixing address restores copy');
check(api.qv("a'b") === "'a'\\''b'", 'generic single quote escaping stable');
check(api.val('missing-element') === '', 'missing input remains harmless');
set('ws-mode', 'cdn'); set('wspt', '2083'); set('ws_cdn_sni', '');
check(command().startsWith('#'), 'CDN enabled without ws_cdn_sni returns error comment');
check(el('copy').disabled, 'CDN without ws_cdn_sni disables copy');
set('ws_cdn_sni', 'sni.example');
check(!command().startsWith('#') && !el('copy').disabled, 'filling ws_cdn_sni restores runnable command');
set('ws-mode', ''); command();
const parsed = api.parseBashAssignments("vlrt=2083 hypt=11443 name='HK O'\\''Reilly' xm ins");
check(parsed.vlrt === '2083' && parsed.name === "HK O'Reilly", 'command backfill parses quoted assignments');
check(api.applyCommandText("vlrt=2083 hypt=11443 name='HK' xm ins") >= 3, 'applyCommandText populates fields');
check(api.applyCommandText("otpt=24444 ot_name='Edge' ot_quic_window=high xm ins") >= 3, 'Otter command backfill populates Otter controls');
check(el('otpt').value === '24444' && el('ot_name').value === 'Edge' && el('ot_quic_window').value === 'high', 'Otter options round-trip through command backfill');
check(api.applyCommandText("tupt=10443 tuic_zero_rtt=1 xm ins") >= 2, 'TUIC command backfill accepts early-data option');
check(el('tuic_zero_rtt').value === '1' && el('advanced-net').value === 'on', 'TUIC backfill enables advanced options');
set('advanced-net', '');
api.applyCommandText("tupt=10443 tuic_zero_rtt=0 xm ins");
check(el('tuic_zero_rtt').value === '0' && el('advanced-net').value === 'on', 'TUIC disable backfill preserves explicit zero');
check(el('vlrt').value === '2083' && el('xm-tail').value === 'ins', 'applyCommandText updates protocol port and tail');
set('xrpt', '2083'); api.validateForm();
check(el('port-validation').style.display === '' && /冲突/.test(el('port-validation').textContent), 'duplicate active ports show conflict warning');
set('xrpt', '2084'); set('uuid', '12345678-1234-4123-8123-123456789abc');
set('passwd', 'SecretCase'); set('show-secrets', '');
api.regen();
check(!el('cmd').value.includes('SecretCase') && !el('cmd').value.includes('12345678-1234-4123-8123-123456789abc'), 'preview masks credentials by default');
await el('copy').events.click();
check(clipboard.text.includes('SecretCase') && clipboard.text.includes('12345678-1234-4123-8123-123456789abc'), 'copy preserves the full generated command');
el('show-secrets').checked = true; api.regen();
check(el('cmd').value.includes('SecretCase'), 'explicit reveal shows credentials');
set('xm-tail', 'rep'); clipboard.text = 'unchanged';
await el('copy').events.click();
check(clipboard.text === 'unchanged', 'replacement copy requires action confirmation');
allowReplace = true; await el('copy').events.click();
check(clipboard.text.includes('XM_CONFIRM_REPLACE=') && clipboard.text.endsWith('xm rep'), 'confirmed replacement includes CLI confirmation flag');
console.log('PASS ' + checks + ' frontend behavior checks (real inline code, mocked DOM; no shell execution)');
})().catch(error => { console.error(error); process.exitCode = 1; });
