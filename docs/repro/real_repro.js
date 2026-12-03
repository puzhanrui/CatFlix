// 真机同版本复现：a.js(md5 bbdc8e8c...) + Node18.20.4 + cat-compat + cat_host
// 目标：复现真机日志中的 detail HTTP 500，定位精确原因
'use strict';
const http = require('http');
const HOST = '127.0.0.1', PORT = 9988, KW = '斗破苍穹';

function req(path, body, timeoutMs) {
  return new Promise((resolve) => {
    const payload = body == null ? null : Buffer.from(JSON.stringify(body));
    const headers = { 'Content-Type': 'application/json; charset=utf-8' };
    if (payload) headers['Content-Length'] = payload.length;
    const started = Date.now();
    const r = http.request({ host: HOST, port: PORT, path, method: payload ? 'POST' : 'GET', headers, timeout: timeoutMs || 20000 }, (res) => {
      let raw = ''; res.setEncoding('utf8');
      res.on('data', (c) => { raw += c; });
      res.on('end', () => {
        let obj = null; try { obj = JSON.parse(raw); } catch (_e) {}
        resolve({ status: res.statusCode, ms: Date.now() - started, obj, raw: raw.slice(0, 2000) });
      });
    });
    r.on('timeout', () => { r.destroy(); resolve({ status: 'TIMEOUT', ms: Date.now() - started, raw: '' }); });
    r.on('error', (e) => resolve({ status: 'ERROR', err: e.code || e.message, ms: Date.now() - started, raw: '' }));
    if (payload) r.write(payload);
    r.end();
  });
}

async function main() {
  const cfg = await req('/config');
  const sites = (cfg.obj && cfg.obj.video && cfg.obj.video.sites) || [];
  console.log('真机源 config sites=' + sites.length);

  // 与真机日志一致的源
  const targets = ['nodejs_duoduo', 'nodejs_labi', 'nodejs_huajuan', 'nodejs_guazi', 'nodejs_guanying', 'nodejs_appv7dashixiong', 'nodejs_wexYueYue'];
  for (const key of targets) {
    const site = sites.find((s) => s.key === key);
    if (!site) { console.log('\n### ' + key + ' NOT FOUND'); continue; }
    const api = site.api;
    console.log('\n' + '='.repeat(74));
    console.log('### ' + key + ' api=' + api);
    console.log('='.repeat(74));

    const sr = await req(api + '/search', { kw: KW, wd: KW, key: KW });
    const list = (sr.obj && sr.obj.list) || [];
    console.log('search: status=' + sr.status + ' count=' + list.length + ' ms=' + sr.ms);
    if (!list.length) { console.log('  raw=' + sr.raw); continue; }
    const item = list.find((x) => (x.vod_name || '').indexOf('斗破苍穹') >= 0) || list[0];
    const id = item.vod_id;
    console.log('  sample vod_id=' + JSON.stringify(id) + ' name=' + JSON.stringify(item.vod_name));

    // 完全照 Dart detailLines: POST detail {id: <搜索 vod_id>}
    const dr = await req(api + '/detail', { id: id });
    console.log('detail: status=' + dr.status + ' ms=' + dr.ms + ' body=' + dr.raw.slice(0, 700));

    // 尝试 id 提取数字（若真机需要）
    const m = String(id).match(/(\d+)\.html/);
    if (m) {
      const numId = m[1];
      const dr2 = await req(api + '/detail', { id: numId });
      console.log('detail(id=' + numId + ' extracted): status=' + dr2.status + ' ms=' + dr2.ms + ' body=' + dr2.raw.slice(0, 400));
    }
  }
}
main();
