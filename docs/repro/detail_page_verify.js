// 验证 R14 详情页新策略：只对搜索已命中的源逐个 detail→play，低并发4
// 对比修前 R13 全源 search+detail 风暴
'use strict';
const http=require('http');
const PORT=9990; // no-wasm 真机源
function rq(path,body,to){return new Promise(r=>{const d=body==null?null:Buffer.from(JSON.stringify(body));const h={'Content-Type':'application/json'};if(d)h['Content-Length']=d.length;const t=Date.now();const q=http.request({host:'127.0.0.1',port:PORT,path,method:d?'POST':'GET',headers:h,timeout:to||9000},s=>{let b='';s.setEncoding('utf8');s.on('data',c=>b+=c);s.on('end',()=>{let o=null;try{o=JSON.parse(b)}catch(e){}r({status:s.statusCode,obj:o,ms:Date.now()-t})})});q.on('timeout',()=>{q.destroy();r({status:'TIMEOUT',ms:Date.now()-t})});q.on('error',e=>r({status:'ERR:'+e.code,ms:Date.now()-t}));if(d)q.write(d);q.end()})}
function parseLines(rec){const from=String(rec.vod_play_from||rec.play_from||'');const url=String(rec.vod_play_url||rec.play_url||'');if(!from||!url)return[];const flags=from.split('$$$').filter(Boolean);const blocks=url.split('$$$');const out=[];for(let i=0;i<blocks.length&&i<flags.length;i++){const eps=blocks[i].split('#').filter(Boolean);if(!eps.length)continue;const first=eps[0];const sep=first.indexOf('$');const tok=sep>=0?first.slice(sep+1):first;if(tok)out.push({flag:flags[i],token:tok,eps:eps.length})}return out}
(async()=>{
const cfg=await rq('/config');const sites=(cfg.obj&&cfg.obj.video&&cfg.obj.video.sites)||[];
const byKey={};for(const s of sites)byKey[s.key]=s;
// 模拟搜索阶段已命中的同源条目（目标片名「斗破苍穹年番」，取若干真实命中源及其 id）
const KW='斗破苍穹';
const hitSources=[];
for(const key of ['nodejs_duoduo','nodejs_labi','nodejs_huajuan','nodejs_appv7dashixiong','nodejs_wexYueYue','nodejs_guanying','nodejs_pianku','nodejs_bilibili']){
 const s=byKey[key];if(!s)continue;const sr=await rq(s.api+'/search',{kw:KW,wd:KW,key:KW},12000);
 const it=(sr.obj&&sr.obj.list||[]).find(x=>(x.vod_name||'').includes('斗破苍穹'))||(sr.obj&&sr.obj.list||[])[0];
 if(it&&it.vod_id)hitSources.push({key,id:it.vod_id,api:s.api});
}
console.log('搜索已命中同源条目数='+hitSources.length+'（详情页只探测这些，不再全源扫）');
console.log('条目='+JSON.stringify(hitSources.map(x=>x.key+':'+String(x.id).slice(0,24))));

// R14 详情页：并发4，逐个 detail→play（detail 一次拿元信息+线路，play 首集验证）
let cursor=0,stop=false,lines=0;const found=[];const stat={detail200:0,detail500:0,detailTO:0,play200:0,play500:0};
const t0=Date.now();
async function worker(){
 while(!stop&&cursor<hitSources.length){
  const h=hitSources[cursor++];
  const dr=await rq(h.api+'/detail',{id:h.id},9000);
  if(dr.status===200){
   stat.detail200++;const rec=(dr.obj&&dr.obj.list&&dr.obj.list[0])||dr.obj||{};
   const ls=parseLines(rec);
   if(!ls.length)continue;
   // 首线路首集 play
   const pr=await rq(h.api+'/play',{flag:ls[0].flag,id:ls[0].token},9000);
   if(pr.status===200){stat.play200++;const u=pr.obj&&(pr.obj.url||'');found.push({key:h.key,flag:ls[0].flag,eps:ls[0].eps,url:String(u).slice(0,70)});lines+=ls.length;}
   else stat.play500++;
  } else if(dr.status===500)stat.detail500++;
  else if(dr.status==='TIMEOUT')stat.detailTO++;
 }
}
await Promise.all(Array.from({length:4},worker));
console.log('\n=== R14 详情页策略结果 ===');
console.log('耗时='+(Date.now()-t0)+'ms');
console.log('STAT='+JSON.stringify(stat));
console.log('拿到线路的源='+lines+' 条线路');
for(const f of found)console.log('  '+f.key+' | '+f.flag+' | '+f.eps+'集 | '+f.url);
console.log('\n对比修前 R13 全源风暴: detail500=4, search500=10, detailTO=2, other=38, 无线路展示');
})();
