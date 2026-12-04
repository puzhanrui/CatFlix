// R18 QA 回归测试：逐行复刻 Dart NodeCatClient.parseDetailInfo / _parseResourceLabel
// 用真实存证 duoduo_detail_doupo.json 验证解析正确性，并覆盖标签提取与普通剧集回归。
// 用法：node docs/repro/r18_qa_regression_test.js
'use strict';
const fs = require('fs');
const path = require('path');

let PASS = 0;
let FAIL = 0;
const FAILS = [];

function ok(cond, name, detail) {
  if (cond) { PASS++; console.log('  [PASS] ' + name + (detail ? ' :: ' + detail : '')); }
  else { FAIL++; FAILS.push(name + (detail ? ' :: ' + detail : '')); console.log('  [FAIL] ' + name + (detail ? ' :: ' + detail : '')); }
}
function eq(actual, expected, name) {
  ok(actual === expected, name, 'expected=' + JSON.stringify(expected) + ' actual=' + JSON.stringify(actual));
}

// ---------- Dart 逻辑逐行复刻 ----------
// Dart: _detailRecord
function detailRecord(data) {
  const list = data['list'];
  if (Array.isArray(list) && list.length) {
    const first = list[0];
    if (first && typeof first === 'object') return first;
  }
  return data;
}
// Dart: _parseResourceLabel —— RegExp(r'^\[([^\]]+)\]') / indexOf('【')
function parseResourceLabel(rawName) {
  const name = String(rawName).trim();
  const m = name.match(/^\[([^\]]+)\]/);
  const size = m ? m[1] : '';
  let fileName = m ? name.slice(m[0].length).trim() : name; // m[0].length == Dart sizeMatch.end
  const bracket = fileName.indexOf('【');
  if (bracket >= 0) fileName = fileName.slice(0, bracket).trim();
  return { size: size, fileName: fileName === '' ? name : fileName };
}
// Dart: parseDetailInfo
function parseDetailInfo(data) {
  const rec = detailRecord(data);
  const pic = str(rec['vod_pic'] ?? rec['pic'] ?? '');
  let rawFrom = str(rec['vod_play_from'] ?? rec['play_from'] ?? '');
  let rawUrl = str(rec['vod_play_url'] ?? rec['play_url'] ?? '');
  if (rawFrom === '' || rawUrl === '') {
    const downFrom = str(rec['vod_down_from'] ?? '');
    const downUrl = str(rec['vod_down_url'] ?? '');
    if (rawFrom === '') rawFrom = downFrom;
    if (rawUrl === '') rawUrl = downUrl;
  }
  const flags = rawFrom.split('$$$').filter((s) => s !== '');
  const blocks = rawUrl.split('$$$');
  const lines = [];
  const resources = [];
  for (let i = 0; i < blocks.length && i < flags.length; i++) {
    const eps = blocks[i].split('#').filter((s) => s !== '');
    if (eps.length === 0) continue;
    const episodes = [];
    for (let j = 0; j < eps.length; j++) {
      const sep = eps[j].indexOf('$'); // Dart indexOf('$') —— 取第一个 $
      const name = sep >= 0 ? eps[j].slice(0, sep) : eps[j];
      const token = sep >= 0 ? eps[j].slice(sep + 1) : eps[j];
      if (token === '') continue;
      episodes.push({ name: name, token: token, index: j });
      const label = parseResourceLabel(name);
      resources.push({
        flag: flags[i], name: name, fileName: label.fileName, size: label.size,
        token: token, line: i, index: j, cover: pic,
      });
    }
    if (episodes.length === 0) continue;
    lines.push({
      flag: flags[i], name: episodes[0].name, token: episodes[0].token,
      line: i, episodes: episodes,
    });
  }
  return {
    title: str(rec['vod_name'] ?? rec['name'] ?? ''), pic: pic,
    lines: lines, resources: resources,
    hasLines: lines.length > 0, hasResources: resources.length > 0,
  };
}
function str(v) { return v == null ? '' : String(v); }

// ---------- 测试 1：真实 JSON 解析正确性 ----------
console.log('\n=== T1 解析正确性（duoduo_detail_doupo.json 真实 detail） ===');
const ev = JSON.parse(fs.readFileSync(path.join(__dirname, 'duoduo_detail_doupo.json'), 'utf8'));
const info = parseDetailInfo(ev.raw_detail_response);
eq(info.title, '斗破苍穹年番', 'T1.1 title');
eq(info.lines.length, 1, 'T1.2 lines 数（单线路）');
eq(info.lines[0].flag, '迅雷原画', 'T1.3 flag');
eq(info.resources.length, 107, 'T1.4 资源卡片数=107');
eq(info.hasResources, true, 'T1.5 hasResources=true');
ok(info.resources[0].fileName === '片头.mp4', 'T1.6 第1张 fileName=片头.mp4', 'actual=' + JSON.stringify(info.resources[0].fileName));
ok(info.resources[1].fileName === '片尾.mp4', 'T1.7 第2张 fileName=片尾.mp4', 'actual=' + JSON.stringify(info.resources[1].fileName));
eq(info.resources[0].size, '71.2MB', 'T1.8 第1张 size=71.2MB');
eq(info.resources[1].size, '55.9MB', 'T1.9 第2张 size=55.9MB');
ok(info.resources[0].name.startsWith('[71.2MB]片头.mp4【'), 'T1.10 name 保留原始[size]+【说明】', 'name=' + JSON.stringify(info.resources[0].name.slice(0, 30)));
ok(info.resources[0].cover.length > 0, 'T1.11 cover=vod_pic 兜底', 'cover.len=' + info.resources[0].cover.length);

// token 完整性：全部 107 个 token 必须是完整 base64（未被第一个 '$' 截断 / 无中文/【】污染）
let badToken = 0, decodeFail = 0, noProvider = 0;
for (const r of info.resources) {
  if (!/^[A-Za-z0-9+/=_-]+$/.test(r.token)) badToken++;
  try {
    const j = JSON.parse(Buffer.from(r.token, 'base64').toString('utf8'));
    if (!j.providerId) noProvider++;
  } catch (e) { decodeFail++; }
}
eq(badToken, 0, 'T1.12 107 个 token 均为完整 base64（无截断/污染）');
eq(decodeFail, 0, 'T1.13 107 个 token 均可 base64 解码为 JSON');
eq(noProvider, 0, 'T1.14 解码 JSON 均含 providerId');
console.log('  [INFO] token[0].len=' + info.resources[0].token.length +
  ' head=' + JSON.stringify(info.resources[0].token.slice(0, 24)));
const t0 = JSON.parse(Buffer.from(info.resources[0].token, 'base64').toString('utf8'));
console.log('  [INFO] token[0] decoded keys=' + JSON.stringify(Object.keys(t0)) +
  ' providerId=' + JSON.stringify(t0.providerId));
// 逐条 token 长度与原始 entry 后半段严格一致（防截断）
const rec = ev.raw_detail_response.list[0];
const rawEntries = String(rec.vod_play_url).split('#').filter((s) => s !== '');
let tokenMismatch = 0;
for (let k = 0; k < Math.min(rawEntries.length, info.resources.length); k++) {
  const s = rawEntries[k]; const sep = s.indexOf('$');
  const expectedToken = sep >= 0 ? s.slice(sep + 1) : s;
  if (expectedToken !== info.resources[k].token) tokenMismatch++;
}
eq(tokenMismatch, 0, 'T1.15 每条 token 与原始 entry 完全一致（零截断）');

// ---------- 测试 2：_parseResourceLabel 标签提取 ----------
console.log('\n=== T2 标签提取（_parseResourceLabel） ===');
let L = parseResourceLabel('[71.2MB]片头.mp4【D - 斗P丨石皮 蒼 宆/片头尾】');
eq(L.size, '71.2MB', 'T2.1 有大小前缀 size');
eq(L.fileName, '片头.mp4', 'T2.2 有大小前缀 fileName（去【说明】）');
L = parseResourceLabel('第12集');
eq(L.size, '', 'T2.3 普通集名 size 为空');
eq(L.fileName, '第12集', 'T2.4 普通集名 fileName 非空');
L = parseResourceLabel('  第3集  ');
eq(L.fileName, '第3集', 'T2.5 前后空白被 trim');
eq(L.size, '', 'T2.6 trim 后 size 为空');
L = parseResourceLabel('[1080P]');
eq(L.fileName, '[1080P]', 'T2.7 只有大小前缀时 fileName 回退原 name');
eq(L.size, '1080P', 'T2.8 只有大小前缀时 size 仍提取');
L = parseResourceLabel('第5集【高能】');
eq(L.fileName, '第5集', 'T2.9 无 size 但有【说明】也被剥离');
eq(L.size, '', 'T2.10 无 size 前缀 size 为空');

// ---------- 测试 3：普通剧集源回归 ----------
console.log('\n=== T3 普通剧集源回归（A$$$B 多线路） ===');
const normalDetail = {
  list: [{
    vod_name: '测试剧', vod_pic: 'http://pic',
    vod_play_from: 'A$$$B',
    vod_play_url: '第1集$t1#第2集$t2$$$第1集$b1#第2集$b2#第3集$b3',
  }],
};
const ni = parseDetailInfo(normalDetail);
eq(ni.lines.length, 2, 'T3.1 lines 数=2');
eq(ni.lines[0].flag, 'A', 'T3.2 line0 flag 原始值=A');
eq(ni.lines[1].flag, 'B', 'T3.3 line1 flag 原始值=B');
eq(ni.lines[0].episodes.length, 2, 'T3.4 line0 episodes=2');
eq(ni.lines[1].episodes.length, 3, 'T3.5 line1 episodes=3');
eq(ni.lines[0].episodes[0].name, '第1集', 'T3.6 ep name');
eq(ni.lines[0].episodes[0].token, 't1', 'T3.7 ep token');
eq(ni.lines[1].episodes[2].token, 'b3', 'T3.8 末集 token');
eq(ni.resources.length, 5, 'T3.9 资源卡片数=2+3=5');
eq(ni.resources[0].flag, 'A', 'T3.10 卡片 flag=A（未被展示串污染）');
eq(ni.resources[4].flag, 'B', 'T3.11 末卡片 flag=B');
eq(ni.lines[0].flag.includes('集'), false, 'T3.12 flag 无"（N集）"展示后缀');

// ---------- 测试 3b：vod_down_* 回退 ----------
console.log('\n=== T3b vod_down_* 回退 ===');
const downDetail = { list: [{ vod_name: '网盘片', vod_down_from: '迅雷云盘', vod_down_url: '[1MB]a.mp4$tk1#[2MB]b.mp4$tk2' }] };
const di = parseDetailInfo(downDetail);
eq(di.resources.length, 2, 'T3b.1 回退后卡片数=2');
eq(di.resources[0].flag, '迅雷云盘', 'T3b.2 回退 flag');
eq(di.resources[0].fileName, 'a.mp4', 'T3b.3 回退 fileName');

// ---------- 汇总 ----------
console.log('\n===== SUMMARY =====');
console.log('PASS=' + PASS + ' FAIL=' + FAIL);
if (FAIL) { console.log('FAILED CASES:'); FAILS.forEach((f) => console.log('  - ' + f)); process.exit(1); }
console.log('ALL GREEN');
