import fs from 'node:fs';
import assert from 'node:assert/strict';
import {chromium} from 'playwright-core';
const out=process.env.OUT, base='http://127.0.0.1:8082', delay=ms=>new Promise(r=>setTimeout(r,ms));
const pin=JSON.parse(fs.readFileSync(out+'/Package.resolved')).pins.find(p=>p.identity==='traceway-ios');
assert.equal(pin.state.version,'2.1.0');assert.equal(pin.state.revision,'ef4620a98ff1a756cba75d93bb8afcd2b144b2fc');
let token;
async function api(path,body){const r=await fetch(base+'/api/'+path,{method:body?'POST':'GET',headers:{'Content-Type':'application/json',...(token?{Authorization:'Bearer '+token}:{})},...(body?{body:JSON.stringify(body)}:{})});assert.ok(r.ok,path+' '+r.status);return r.json()}
const login=await api('login',{email:'admin@localhost.com',password:'admin'});token=login.token;
const projects=await api('projects');const p=(projects.data||projects).find(p=>p.name==='iOS App');
const q='projectId='+p.id;let session,recording,details,timeline;
for(let i=0;i<45;i++){
 const now=Date.now();
 const list=await api('sessions?'+q,{fromDate:new Date(now-3600000).toISOString(),toDate:new Date(now+60000).toISOString(),pagination:{page:1,pageSize:50}});
 session=list.data.find(s=>s.hasRecording);
 if(session){details=await api('sessions/'+session.id+'?'+q,{});recording=await api('sessions/'+session.id+'/recording?'+q+'&startedAt='+encodeURIComponent(session.startedAt));if(details.exceptions.length&&JSON.stringify(recording.events).includes('iOS Completed'))break}
 await delay(2000);
}
assert.ok(session?.hasRecording);assert.ok(details.exceptions.length);
timeline=await api('sessions/'+session.id+'/timeline?'+q+'&from='+encodeURIComponent(session.startedAt)+'&to='+encodeURIComponent(new Date(Date.now()+60000).toISOString()));
const result={id:session.id,startedAt:session.startedAt,version:pin.state.version,revision:pin.state.revision,events:recording.events.length,logs:timeline.logs.length,actions:timeline.actions.length,issue:details.exceptions[0].stackTrace.split('\n')[0],states:[]};
fs.writeFileSync(out+'/recording.json',JSON.stringify(recording));
fs.writeFileSync(out+'/ios.json',JSON.stringify(result,null,2));
const browser=await chromium.launch({channel:'chrome',headless:true});
try {
 const page=await browser.newPage({viewport:{width:1440,height:1000}});
 await page.addInitScript(({token,orgs,id})=>{localStorage.setItem('AUTH_TOKEN',token);localStorage.setItem('USER_ORGANIZATIONS',JSON.stringify(orgs));localStorage.setItem('CURRENT_PROJECT_ID',id)},{token,orgs:login.organizations,id:p.id});
 const url=base+'/sessions/'+session.id+'?'+q+'&t='+encodeURIComponent(session.startedAt);
 await page.goto(base);await delay(1800);await page.goto(url);await delay(2000);if(!page.url().includes(session.id))await page.goto(url);
 const player=page.locator('.replayer-wrapper iframe').first();await player.waitFor();
 const bar=page.locator('.rr-progress').first();await bar.scrollIntoViewIfNeeded();const box=await bar.boundingBox();
 const times=recording.events.map(e=>e.timestamp), start=Math.min(...times),duration=Math.max(1,Math.max(...times)-start);
 const targets=recording.events.filter(e=>/iOS (Ready|Advanced|Completed)/.test(JSON.stringify(e))).map(e=>Math.min(.998,(e.timestamp-start+400)/duration));
 for(const frac of [.02,...targets,...Array.from({length:20},(_,i)=>(i+1)/20*.998)]){
  await page.mouse.click(box.x+(box.width-1)*frac,box.y+box.height/2);await delay(350);
  const frame=await (await player.elementHandle()).contentFrame();const text=await frame.locator('body').innerText();
  for(const state of ['Ready','Advanced','Completed'])if(text.includes('iOS '+state)&&!result.states.includes(state))result.states.push(state);
  if(result.states.length===3){await player.screenshot({path:out+'/ios.png'});break}
 }
 fs.writeFileSync(out+'/ios.json',JSON.stringify(result,null,2));
 assert.equal(result.states.length,3,JSON.stringify(result));
}finally{await browser.close()}
