// R18 决定性实验：验证 play(flag, token) 对「迅雷原画」网盘线路的返回。
// 目的：区分两种猜测——(A) 未解析 vod_down_*；(B) play 返回空导致 played.isEmpty → 无线路。
// 证据来源：duoduo_detail_doupo.json（上一步真实 detail 存证）。
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = Number(process.argv[2] || 9988);
const EVIDENCE = process.argv[3] || path.join(__dirname, 'duoduo_detail_doupo.json');
const ev = JSON.parse(fs.readFileSync(EVIDENCE, 'utf8'));
const rec = ev.raw_detail_response.list[0];

function req(pathName, body, timeoutMs) {
  return new Promise((resolve) => {
    const payload = body == null ? null : Buffer.from(JSON.stringify(body));
    const headers = { 'Content-Type': 'application/json; charset=utf-8' };
    if (payload) headers['Content-Length'] = payload.length;
    const started = Date.now();
    const r = http.request(
      { host: '127.0.0.1', port: PORT, path: pathName, method: payload ? 'POST' : 'GET', headers, timeout: timeoutMs || 20000 },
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

async function main() {
  const api = '/spider/duoduo/3';
  const flag = rec.vod_play_from; // "迅雷原画"
  const entries = String(rec.vod_play_url).split('#').filter(Boolean);
  console.log('FLAG=' + JSON.stringify(flag) + ' ENTRIES=' + entries.length);

  // 复刻 Dart parseDetailInfo 的分集切法：每集 name$token，取第一个 '$'。
  const first = entries[0];
  const sep = first.indexOf('$');
  const firstName = sep >= 0 ? first.slice(0, sep) : first;
  const token = sep >= 0 ? first.slice(sep + 1) : first;
  console.log('FIRST_NAME=' + JSON.stringify(firstName));
  console.log('TOKEN_LEN=' + token.length + ' TOKEN_HEAD=' + JSON.stringify(token.slice(0, 40)));

  // base64 解码 token，看它到底是什么结构。
  try {
    const decoded = Buffer.from(token, 'base64').toString('utf8');
    console.log('TOKEN_DECODED_HEAD=' + JSON.stringify(decoded.slice(0, 400)));
    const j = JSON.parse(decoded);
    console.log('TOKEN_DECODED_KEYS=' + JSON.stringify(Object.keys(j)));
    console.log('  providerId=' + JSON.stringify(j.providerId) + ' quality=' + JSON.stringify(j.quality));
    console.log('  name=' + JSON.stringify(j.name));
    console.log('  mode=' + JSON.stringify(j.mode));
    if (j.playToken) {
      const pt = typeof j.playToken === 'string' ? j.playToken : JSON.stringify(j.playToken);
      console.log('  playToken.len=' + pt.length + ' playToken.head=' + JSON.stringify(pt.slice(0, 120)));
    }
  } catch (e) {
    console.log('TOKEN_DECODE_FAIL=' + e.message);
  }

  // ★ 决定性实验 1：完全照 Dart play(site, flag, token) —— POST {flag, id}。
  const pr = await req(api + '/play', { flag: flag, id: token }, 25000);
  console.log('\n=== play(flag=' + JSON.stringify(flag) + ', id=<token>) ===');
  console.log('status=' + pr.status + ' ms=' + pr.ms);
  console.log('raw=' + pr.raw.slice(0, 900));
  if (pr.obj) {
    const keys = Object.keys(pr.obj);
    console.log('respKeys=' + JSON.stringify(keys));
    if (pr.obj.url != null) console.log('url=' + JSON.stringify(String(pr.obj.url).slice(0, 300)));
    if (Array.isArray(pr.obj.urls)) console.log('urls.len=' + pr.obj.urls.length);
    if (Array.isArray(pr.obj.list)) console.log('list.len=' + pr.obj.list.length);
  }

  // ★ 决定性实验 2：把整个 name$token（首集原始串）当 id 传。
  const pr2 = await req(api + '/play', { flag: flag, id: first }, 25000);
  console.log('\n=== play(flag=' + JSON.stringify(flag) + ', id=<name$token>) ===');
  console.log('status=' + pr2.status + ' raw=' + pr2.raw.slice(0, 500));

  // ★ 决定性实验 3：尝试 flag 传空 / "迅雷"（看是否 flag 名不匹配）。
  for (const alt of ['', '迅雷']) {
    const pa = await req(api + '/play', { flag: alt, id: token }, 25000);
    console.log('\n=== play(flag=' + JSON.stringify(alt) + ', id=<token>) ===');
    console.log('status=' + pa.status + ' raw=' + pa.raw.slice(0, 400));
  }
}
main().catch((e) => { console.error('FATAL', e); process.exit(9); });
