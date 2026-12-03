const http=require('http');
const PORT=9990;
function rq(path,body,to){return new Promise(r=>{const d=body==null?null:Buffer.from(JSON.stringify(body));const h={'Content-Type':'application/json'};if(d)h['Content-Length']=d.length;const t=Date.now();const q=http.request({host:'127.0.0.1',port:PORT,path,method:d?'POST':'GET',headers:h,timeout:to||12000},s=>{let b='';s.setEncoding('utf8');s.on('data',c=>b+=c);s.on('end',()=>{let o=null;try{o=JSON.parse(b)}catch(e){}r({status:s.statusCode,obj:o,ms:Date.now()-t})})});q.on('timeout',()=>{q.destroy();r({status:'TIMEOUT',ms:Date.now()-t})});q.on('error',e=>r({status:'ERR:'+e.code,ms:Date.now()-t}));if(d)q.write(d);q.end()})}
(async()=>{
const cfg=await rq('/config');const sites=(cfg.obj&&cfg.obj.video&&cfg.obj.video.sites)||[];
console.log('sites='+sites.length);
const title='斗破苍穹年番';const hitKey='nodejs_duoduo';const hitId='/index.php/vod/detail/id/10043.html';
const stat={detail200:0,detail500:0,detail404:0,detail403:0,detailTO:0,search200:0,search500:0,searchTO:0,linesFound:0,other:0};
let cursor=0;const examples={};
async function collect(site){
  let id;
  if(site.key===hitKey){id=hitId;}
  else{const sr=await rq(site.api+'/search',{kw:title,wd:title,key:title},12000);
    if(sr.status===200){stat.search200++;const l=(sr.obj&&sr.obj.list)||[];const it=l.find(x=>(x.vod_name||'').includes('斗破苍穹'))||l[0];id=it&&it.vod_id;}
    else if(sr.status===500){stat.search500++;examples['search500_'+site.key]=sr.obj&&sr.obj.message;return;}
    else if(sr.status==='TIMEOUT'){stat.searchTO++;return;}
    else{stat.other++;return;}
  }
  if(!id){stat.other++;return;}
  const dr=await rq(site.api+'/detail',{id},12000);
  if(dr.status===200){stat.detail200++;const rec=(dr.obj&&dr.obj.list&&dr.obj.list[0])||{};if(rec.vod_play_url)stat.linesFound++;}
  else if(dr.status===500){stat.detail500++;examples['detail500_'+site.key]=dr.obj&&dr.obj.message;}
  else if(dr.status===404){stat.detail404++;}
  else if(dr.status===403){stat.detail403++;}
  else if(dr.status==='TIMEOUT'){stat.detailTO++;}
  else stat.other++;
}
async function worker(){while(cursor<sites.length){const s=sites[cursor++];try{await collect(s)}catch(e){stat.other++}}}
const N=24;
console.log('并发='+N+'（模拟真机3页面×8worker）');
const t0=Date.now();
await Promise.all(Array.from({length:N},worker));
console.log('耗时='+(Date.now()-t0)+'ms');
console.log('STAT='+JSON.stringify(stat,null,2));
console.log('EXAMPLES='+JSON.stringify(examples,null,2).slice(0,1500));
})();
