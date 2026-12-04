'use strict';
const http=require('http');
function req(path,body,ms){
  return new Promise(r=>{
    const p=body?Buffer.from(JSON.stringify(body)):null;
    const h={'Content-Type':'application/json; charset=utf-8'}; if(p)h['Content-Length']=p.length;
    const q=http.request({host:'127.0.0.1',port:9988,path,method:p?'POST':'GET',headers:h,timeout:ms||25000},res=>{
      let raw='';res.setEncoding('utf8');res.on('data',c=>raw+=c);res.on('end',()=>{let o=null;try{o=JSON.parse(raw)}catch(e){};r({status:res.statusCode,obj:o,raw});});
    });
    q.on('timeout',()=>{q.destroy();r({status:'TO',raw:''})});q.on('error',e=>r({status:'ERR',err:e.code}));
    if(p)q.write(p);q.end();
  });
}
function clean(s){return String(s||'').replace(/[\u200B-\u200D\uFEFF\u200E\u200F]/g,'').trim();}
// 复刻 Dart parseDetailInfo 的 name/token 切分
function parse(eps){
  return eps.split('#').filter(s=>s.length>0).map((seg,j)=>{
    const sep=seg.indexOf('$');
    const name=sep>=0?seg.substring(0,sep):seg;
    const token=sep>=0?seg.substring(sep+1):seg;
    return {j,name,tokenLen:token.length,segHead:seg.substring(0,60)};
  });
}
(async()=>{
  const cfg=await req('/config');
  const sites=(cfg.obj&&cfg.obj.video&&cfg.obj.video.sites)||[];
  console.log('sites='+sites.length);
  for(const key of ['nodejs_labi','nodejs_huajuan','nodejs_duoduo','nodejs_appv7dashixiong','nodejs_wexYueYue']){
    const site=sites.find(s=>s.key===key); if(!site){console.log('\n### '+key+' NOT FOUND');continue;}
    const api=site.api||('/spider/'+key+'/3');
    const sr=await req(api+'/search',{kw:'斗破苍穹',wd:'斗破苍穹',key:'斗破苍穹'},25000);
    const list=(sr.obj&&sr.obj.list)||[];
    const target=list.find(x=>clean(x.vod_name)==='斗破苍穹年番')||list.find(x=>clean(x.vod_name).includes('年番'));
    console.log('\n### '+key+' search='+sr.status+' count='+list.length+' target='+(target?JSON.stringify(clean(target.vod_name)):'NONE'));
    if(!target)continue;
    const dr=await req(api+'/detail',{id:target.vod_id},25000);
    const rec=(dr.obj&&dr.obj.list&&dr.obj.list[0])||dr.obj||{};
    const from=String(rec.vod_play_from||''); const url=String(rec.vod_play_url||'');
    console.log('  detail='+dr.status+' from='+JSON.stringify(from.slice(0,120))+' urlLen='+url.length);
    const flags=from.split('$$$').filter(s=>s);
    const blocks=url.split('$$$');
    for(let i=0;i<Math.min(flags.length,blocks.length);i++){
      const eps=parse(blocks[i]);
      const namesEmpty=eps.filter(e=>e.name.length===0).length;
      console.log('  线路['+i+'] '+JSON.stringify(flags[i])+' 集数='+eps.length+' 空名字='+namesEmpty+' 前3集名='+JSON.stringify(eps.slice(0,3).map(e=>e.name)));
    }
  }
})().catch(e=>{console.error('FATAL',e);process.exit(9)});
