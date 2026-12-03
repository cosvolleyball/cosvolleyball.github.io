// Exercise the deployed page structure with anonymous RPC responses. No hosted database is used.
import assert from "node:assert/strict";
import path from "node:path";
import {readFile,mkdir} from "node:fs/promises";
import {chromium,webkit} from "playwright";
import {fourTeamRoundRobin,fiveTeamRotation,sixTeamRotation} from "../../website/teams/scheduling.mjs";

const engine=process.env.TM_BROWSER || "chromium";
const browser=await ({chromium,webkit})[engine].launch();
const site="https://gym.test";
const api="https://fixture.test";
const root=path.resolve(process.env.GYM_WEBSITE || path.join(import.meta.dirname,"../../website"));
const mime={html:"text/html",mjs:"text/javascript",css:"text/css",png:"image/png",woff2:"font/woff2",svg:"image/svg+xml",webmanifest:"application/manifest+json"};
const first=["Alex","Bailey","Casey","Devon","Emery","Frankie","Gray","Harper","Indy","Jules","Kai","Lane"];
const last=["Brooks","Rivera","Kim","Morgan","Blake","Diaz","Hayes","Frost","Chen","Parker","Banks","Reed"];
function snapshot(count,format) {
  const ids=Array.from({length:count},(_,i)=>"t"+(i+1));
  const teams=ids.map((id,i)=>({
    id,seed:i+1,label:"Team "+(i+1),court:count===6?Math.floor(i/3)+1:null,
    players:Array.from({length:format+(i%3===1?1:0)},(_,j)=>({id:id+"p"+j,name:first[(i*3+j)%first.length]+" "+last[(i+j*2)%last.length],email:"PRIVATE@invalid.test",skill:99}))
  }));
  let schedule;
  if(count===4) schedule=fourTeamRoundRobin(ids);
  else if(count===5) schedule=fiveTeamRotation(ids,ids[0],ids[3]);
  else schedule=sixTeamRotation(ids,ids[0],ids[3]);
  const games=schedule.map(g=>({id:g.court+"-"+g.round,court:g.court,round:g.round,
    team_a_id:g.teams[0],team_b_id:g.teams[1],status:g.round===1?"ready":"scheduled"}));
  return {active:true,session_id:"session",rotation_id:"31ca5200-0000-0000-0000-000000000000",rotation_status:"published",rotation_number:3,
    revision:1,event_title:"Front Range Open Gym",format,teams,games,private_stats:"PRIVATE"};
}

const page=await browser.newPage({viewport:{width:1920,height:1080}});
const errors=[], reads=[];
let state={active:false},subs={},fail=false,docs=0;
page.on("pageerror",e=>errors.push(e.message));
await page.addInitScript(api=>{
  window.TEAMS_MANAGER_STAGING_CONFIG={url:api,publishableKey:"public-fixture"};
  localStorage.setItem("sb-fixture-auth-token","private-session-canary");
},api);
await page.route("**/*",async route=>{
  const req=route.request(), u=new URL(req.url());
  if(u.origin===api) {
    assert.equal(req.method(),"POST");
    assert.equal(req.headers().authorization,undefined);
    assert.equal(req.headers().cookie,undefined);
    const method=u.pathname.split("/").pop();
    assert(["tm_public_snapshot","tm_public_game_subs"].includes(method),method);
    reads.push(method);
    return route.fulfill({status:fail?503:200,json:method==="tm_public_snapshot"?state:subs[req.postDataJSON().p_game_id]||[]});
  }
  if(u.origin===site && u.pathname==="/vendor/supabase-js-2.119.2.mjs") return route.fulfill({contentType:"text/javascript",
    body:'export function createClient(url,key,options){ if(options.auth.persistSession || options.auth.detectSessionInUrl) throw Error("Persistent session");return {channel(){return {on(t,f,fn){window.broadcast=fn;return this},subscribe(fn){window.subscriptionStatus=fn;return this}}},removeChannel(){}}}'});
  assert.equal(u.origin,site);
  if(req.isNavigationRequest()) docs++;
  const file=path.resolve(root,"."+u.pathname+(u.pathname.endsWith("/")?"index.html":""));
  assert(file.startsWith(root+path.sep));
  return route.fulfill({body:await readFile(file),contentType:mime[file.split(".").pop()]});
});
page.setDefaultTimeout(7000);
const board=page.locator("#board");
async function change(next) {
  state={...next,revision:(state.revision||0)+1};
  const before=reads.length;
  await page.evaluate(()=>window.broadcast({payload:{event_title:"PRIVATE broadcast"}}));
  await page.waitForFunction(()=>document.querySelector("#signal").textContent==="Live");
  await page.clock.runFor(1250);
  await page.waitForFunction(()=>document.querySelector("#signal").textContent==="Live");
  assert(reads.length>before);
}
async function layout() {
  const size=await page.evaluate(()=>({
    w:document.documentElement.scrollWidth,h:document.documentElement.scrollHeight,
    font:parseFloat(getComputedStyle(document.querySelector(".roster li")).fontSize),
    boxes:[...document.querySelectorAll(".roster li,.court,.up")].map(el=>{
      const r=el.getBoundingClientRect();return [r.x,r.y,r.right,r.bottom];
    })
  }));
  assert(size.w<=1920 && size.h<=1080,JSON.stringify([size.w,size.h]));
  assert(size.font>=20);
  assert(size.boxes.every(([x,y,r,b])=>x>=0 && y>=0 && r<=1920.1 && b<=1080.1));
  const courts=await page.locator(".court").evaluateAll(els=>els.map(el=>el.getBoundingClientRect().top));
  assert.equal(courts[0],courts[1]);
}
try{
  await page.clock.install();
  await page.goto(site+"/teams/display/");
  await page.getByRole("heading",{name:"No active session"}).waitFor();
  await page.waitForFunction(()=>typeof window.broadcast==="function");
  const subscribed = page.waitForResponse(response=>response.url().endsWith("/tm_public_snapshot"));
  await page.evaluate(()=>window.subscriptionStatus("SUBSCRIBED"));
  await page.clock.runFor(1250);
  await subscribed;
  const idleStart = reads.length;
  await page.clock.fastForward(27000);
  assert.equal(reads.length,idleStart);
  const watchdog = page.waitForResponse(response=>response.url().endsWith("/tm_public_snapshot"));
  await page.clock.fastForward(2000);
  await watchdog;
  assert.equal(reads.length,idleStart+1);
  await page.evaluate(()=>window.subscriptionStatus("CHANNEL_ERROR"));
  assert.equal(await page.getByRole("link",{name:"Teams Manager"}).getAttribute("href"),"../");
  assert.equal(await page.locator("form,input,select,textarea").count(),0);
  assert.equal(await page.locator("button").count(),1);
  await change({...snapshot(4,4),rotation_id:null,teams:[],games:[]});
  await page.getByRole("heading",{name:"Teams are being prepared"}).waitFor();
  for (const count of [4,5,6]) for (const format of [4,5,6]) {
    const fixture=snapshot(count,format);
    const opening=fixture.games.filter(g=>g.round===1);
    opening[0].status="playing";
    if(count===5){
      opening.forEach(g=>{g.status="completed";g.winner_team_id=g.team_a_id;});
      fixture.games.filter(g=>g.round===2).forEach(g=>g.status="playing");
    }
    if(count===6){
      fixture.teams[0].players.pop();
      const p=fixture.teams[2].players[0];
      subs={"1-1":[{player_id:p.id,name:p.name,team_id:"t1"}]};
      fixture.games.filter(g=>g.round>1).forEach(g=>g.team_a_id=null);
    } else subs={};
    await change(fixture);
    await page.waitForFunction(([count,format])=>document.querySelectorAll(".roster").length===count && document.querySelector("#rotation").textContent.includes(format+"v"+format),[count,format]);
    assert.match(await page.locator("#rotation").textContent(), /^Rotation 3 · /);
    assert.equal(await page.locator(".roster li:not(.guest)").count(),fixture.teams.reduce((n,t)=>n+t.players.length,0));
    assert(!(await board.innerText()).includes("PRIVATE"));
    await layout();
    if(count===6) {
      assert.match(await page.locator(".roster").nth(2).innerText(),/Resting[\s\S]*Sub for Team 1/);
      assert.match(await page.locator(".roster").first().innerText(),/Game sub/);
      assert.match(await page.locator(".up").first().innerText(),/Opponent pending/);
    }
    if(count===5) assert.match(await page.locator(".up").first().innerText(),/Resting: Team/);
    if(process.env.GYM_SCREENSHOTS && format===6){
      await mkdir(process.env.GYM_SCREENSHOTS,{recursive:true});
      await page.evaluate(()=>document.fonts.ready);
      await page.screenshot({path:path.join(process.env.GYM_SCREENSHOTS,"Gym-Display-"+count+"-Teams.png")});
    }
  }
  for (const size of [9,12,14]) {
    const dense=snapshot(6,6);
    for (const team of dense.teams) {
      while (team.players.length<size) team.players.push({
        id:team.id+"extra"+team.players.length,name:"Hayden Montgomery"
      });
    }
    dense.event_title="Open gym with "+size+" players per roster";
    await change(dense);
    await page.getByRole("heading",{name:dense.event_title}).waitFor();
    await layout();
  }
  // Different courts can be in different rounds. Never restart the completed court.
  const mixed=snapshot(6,4);
  mixed.games.filter(g=>g.court===1).forEach(g=>{g.status="completed";g.winner_team_id=g.team_a_id;});
  mixed.games.find(g=>g.court===2 && g.round===1).status="completed";
  await change(mixed);
  await page.locator(".court").first().getByText("Completed",{exact:true}).waitFor();
  assert.match(await page.locator(".court").nth(1).innerText(),/Waiting for results/);
  assert.match(await page.locator(".up").first().innerText(),/No further game/);
  const five=snapshot(5,6);
  const player=five.teams[1].players.pop();
  five.teams[0].players.push({...player,name:"Transferred player"});
  await change({...five,rotation_id:"b064f811-next",rotation_number:4});
  await page.locator(".roster").first().getByText("Transferred player").waitFor();
  assert.match(await page.locator("#rotation").textContent(), /^Rotation 4 · /);
  assert.equal(await page.locator(".guest").count(),0);
  const prior=await board.innerHTML(), subCount=reads.filter(r=>r==="tm_public_game_subs").length;
  fail=true;
  await page.clock.runFor(8050);
  await page.locator("#signal").getByText(/Stale/).waitFor();
  assert.equal(await board.innerHTML(),prior);
  fail=false;
  await page.clock.runFor(8050);
  await page.locator("#signal").getByText("Live",{exact:true}).waitFor();
  assert.equal(reads.filter(r=>r==="tm_public_game_subs").length,subCount);
  await page.context().setOffline(true);
  await page.locator("#signal").getByText(/Stale/).waitFor();
  await page.context().setOffline(false);
  await page.locator("#signal").getByText("Live",{exact:true}).waitFor();
  const full=page.locator("#fullscreen");
  if(await full.isVisible()){
    await full.click();await page.waitForFunction(()=>!!document.fullscreenElement);
    await full.click();await page.waitForFunction(()=>!document.fullscreenElement);
  }
  for(const width of [1024,390,320]){
    await page.setViewportSize({width,height:768});
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
    assert.equal(await page.locator(".roster").count(),5);
  }
  five.games.forEach(g=>{g.status="completed";g.winner_team_id=g.team_b_id;});
  await change({...five,rotation_status:"completed"});
  await page.locator("#rotation").getByText(/Rotation complete/).waitFor();
  await change({active:false});
  await page.getByRole("heading",{name:"Session complete"}).waitFor();
  assert.equal(await page.locator(".roster").count(),0);
  assert.equal(docs,1);
  assert.deepEqual(errors,[]);
  console.log("PASS",engine,"nine 1080p format/layout combinations, substitutions, transfer, rounds, privacy, fullscreen availability, session and connectivity transitions");
} finally {await browser.close();}
