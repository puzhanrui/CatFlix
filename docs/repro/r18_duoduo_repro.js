// R18 真机同版本复现：nodejs_duoduo（api /spider/duoduo/3）
// 源脚本：md5 订阅 https://9280.kstore.space/ceshi/index.js.md5 当前值（真实拉取，不内置）
// 目标：search "斗破苍穹" 找到「斗破苍穹年番」→ detail 打印完整原始 JSON 并存证。
// 用法：node r18_duoduo_repro.js <业务端口> <输出文件>
'use strict';
const http = require('http');
const fs = require('fs');

const PORT = Number(process.argv[2] || 9988);
const OUT = process.argv[3] || 'duoduo_detail_doupo.json';
const KEY = 'nodejs_duoduo';
const KW = '斗破苍穹';
const TARGET = '斗破苍穹年番';

function req(path, body, timeoutMs) {
  return new Promise((resolve) => {
    const payload = body == null ? null : Buffer.from(JSON.stringify(body));
    const headers = { 'Content-Type': 'application/json; charset=utf-8' };
    if (payload) headers['Content-Length'] = payload.length;
    const started = Date.now();
    const r = http.request(
      { host: '127.0.0.1', port: PORT, path, method: payload ? 'POST' : 'GET', headers, timeout: timeoutMs || 20000 },
      (res) => {
        let raw = '';
        res.setEncoding('utf8');
        res.on('data', (c) => { raw += c; });
        res.on('end', () => {
          let obj = null;
          try { obj = JSON.parse(raw); } catch (_e) {}
          resolve({ status: res.statusCode, ms: Date.now() - started, obj, raw });
        });
      }
    );
    r.on('timeout', () => { r.destroy(); resolve({ status: 'TIMEOUT', ms: Date.now() - started, raw: '' }); });
    r.on('error', (e) => resolve({ status: 'ERROR', err: e.code || e.message, ms: Date.now() - started, raw: '' }));
    if (payload) r.write(payload);
    r.end();
  });
}

function cleanName(s) {
  // 去零宽字符 / 不可见控制字符，便于精确匹配片名。
  return String(s || '').replace(/[\u200B-\u200D\uFEFF\u200E\u200F]/g, '').trim();
}

async function main() {
  const cfg = await req('/config');
  const sites = (cfg.obj && cfg.obj.video && cfg.obj.video.sites) || [];
  const site = sites.find((s) => s.key === KEY);
  if (!site) {
    console.log('CONFIG_NO_SITE status=' + cfg.status + ' sites=' + sites.length);
    process.exit(2);
  }
  console.log('SITE ' + JSON.stringify({ key: site.key, name: site.name, api: site.api }));

  const api = site.api && site.api.startsWith('/') ? site.api : '/spider/' + KEY + '/3';
  const sr = await req(api + '/search', { kw: KW, wd: KW, key: KW }, 25000);
  const list = (sr.obj && sr.obj.list) || [];
  console.log('SEARCH status=' + sr.status + ' count=' + list.length + ' ms=' + sr.ms);
  list.forEach((x, i) => {
    console.log('  [' + i + '] vod_id=' + JSON.stringify(x.vod_id) + ' vod_name=' + JSON.stringify(cleanName(x.vod_name)));
  });

  // 精确匹配「斗破苍穹年番」；若无精确项，回退包含“年番”。
  let target = list.find((x) => cleanName(x.vod_name) === TARGET);
  if (!target) target = list.find((x) => cleanName(x.vod_name).includes('年番'));
  if (!target) {
    console.log('NO_TARGET_ITEM — 本源当前无「斗破苍穹年番」，仅有上述条目');
    process.exit(3);
  }
  const id = target.vod_id;
  console.log('TARGET vod_id=' + JSON.stringify(id) + ' name=' + JSON.stringify(cleanName(target.vod_name)));

  const dr = await req(api + '/detail', { id }, 25000);
  console.log('DETAIL status=' + dr.status + ' ms=' + dr.ms);

  const rec = (dr.obj && dr.obj.list && dr.obj.list[0]) || dr.obj || {};
  const fields = Object.keys(rec);
  const vodFields = fields.filter((k) => k.startsWith('vod_'));
  console.log('ALL_VOD_FIELDS ' + JSON.stringify(vodFields));
  for (const k of ['vod_play_from', 'vod_play_url', 'vod_down_from', 'vod_down_url']) {
    const v = rec[k];
    console.log('FIELD ' + k + ' exists=' + (v !== undefined) + ' typeof=' + (typeof v) + ' value=' + JSON.stringify(v == null ? null : String(v).slice(0, 300)));
  }

  // 存完整原始 detail 响应（含 list 包裹），作为不可篡改证据。
  const evidence = {
    _meta: {
      source_md5: 'eb02d8db704fe6a047d58efc3dbdbc85',
      url: 'https://9280.kstore.space/ceshi/index.js',
      fetched_at: new Date().toISOString(),
      site_key: KEY,
      search_kw: KW,
      target_name: TARGET,
      matched_vod_id: id,
      detail_status: dr.status,
      node: process.version,
    },
    raw_detail_response: dr.obj,
    raw_detail_text: dr.raw,
  };
  fs.writeFileSync(OUT, JSON.stringify(evidence, null, 2), 'utf8');
  console.log('EVIDENCE_SAVED ' + OUT);
}
main().catch((e) => { console.error('FATAL', e); process.exit(9); });
