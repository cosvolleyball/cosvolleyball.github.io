import { selectedConfig, watchPublicChanges } from "../public-feed.mjs";
import { boardView, courtViews } from "./board.mjs";

const $ = id => document.getElementById(id);
let lastSnapshot, lastGood = 0, lastKey, sessionEnded = false;
let busy = false, pending = false, stopWatching, liveClient;
function signal(text, stale=false) {
  $("signal").textContent = text;
  $("signal").classList.toggle("stale",stale);
}
function unavailable() {
  const time=lastGood && new Date(lastGood).toLocaleTimeString([], {hour:"numeric",minute:"2-digit"});
  signal(time ? "Stale · Updated "+time : "Waiting for connection",true);
  if (!lastGood) $("board").innerHTML='<section class="empty"><h2>Live data unavailable</h2><p>Reconnecting to Teams Manager…</p></section>';
}

// These are anonymous public reads even if the browser also holds an organizer session.
async function read(method,args={}) {
  const response=await fetch(selectedConfig.url+"/rest/v1/rpc/"+method,{
    method:"POST",cache:"no-store",credentials:"omit",referrerPolicy:"no-referrer",
    headers:{apikey:selectedConfig.publishableKey,"Content-Type":"application/json"},
    body:JSON.stringify(args),signal:AbortSignal.timeout(12000)
  });
  if (!response.ok) throw new Error("Public session unavailable");
  return response.json();
}
async function refresh() {
  if (document.hidden || !selectedConfig) return;
  if (!navigator.onLine) { unavailable(); return; }
  if (lastGood && Date.now()-lastGood>16000) unavailable();
  if (busy) { pending=true; return; }
  busy=true;
  try {
    const s=await read("tm_public_snapshot");
    const key=JSON.stringify([s.active,s.session_id,s.rotation_id,s.revision]);
    if(key!==lastKey) {
      const subs={};
      if (s.rotation_status==="published" && s.teams?.length===6) {
        const active=courtViews(s.games).map(c=>c.current).filter(g=>g && ["ready","playing"].includes(g.status));
        await Promise.all(active.map(async g=>{subs[g.id]=await read("tm_public_game_subs",{p_game_id:g.id});}));
      }
      if(s.active) sessionEnded=false;
      else if(lastSnapshot?.active) sessionEnded=true;
      const view=boardView(s,subs,sessionEnded);
      $("event-name").textContent=view.name;
      $("rotation").textContent=view.rotation;
      $("board").innerHTML=view.html;
      lastSnapshot=s;
      lastKey=key;
    }
    lastGood=Date.now();
    if(navigator.onLine) signal("Live"); else unavailable();
  } catch { unavailable(); }
  finally {
    busy=false;
    if (pending) {pending=false; void refresh();}
  }
}
function startWatching() {
  stopWatching?.();
  stopWatching=watchPublicChanges(liveClient,refresh);
}
if (selectedConfig) {
  startWatching();
  void refresh();
  // Static reads and polling work even when the optional realtime SDK is unavailable.
  import("https://esm.sh/@supabase/supabase-js@2.119.2/es2022/supabase-js.bundle.mjs")
    .then(({createClient})=>{
      liveClient=createClient(selectedConfig.url,selectedConfig.publishableKey,{
        auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false,storageKey:"gym-display-anonymous"}
      });
      if (stopWatching) startWatching();
    }).catch(()=>{});
} else unavailable();
window.addEventListener("offline",unavailable);
window.addEventListener("online",refresh);
document.addEventListener("visibilitychange",()=>{ if(!document.hidden) void refresh(); });
window.addEventListener("pagehide",()=>{stopWatching?.();stopWatching=null;});
window.addEventListener("pageshow",e=>{if(e.persisted && selectedConfig){startWatching();void refresh();}});

const fullscreen=$("fullscreen");
if (document.fullscreenEnabled) {
  fullscreen.hidden=false;
  fullscreen.onclick=async ()=>{
    try {
      if(document.fullscreenElement) await document.exitFullscreen();
      else await document.documentElement.requestFullscreen();
    } catch { fullscreen.title="Fullscreen is unavailable in this browser window"; }
  };
  document.addEventListener("fullscreenchange",()=>{
    fullscreen.textContent=document.fullscreenElement?"Exit fullscreen":"Fullscreen";
  });
}
async function keepAwake() {
  if (!document.hidden && navigator.wakeLock) {
    try { await navigator.wakeLock.request("screen"); } catch { /* Device policy may decline. */ }
  }
}
void keepAwake();
document.addEventListener("visibilitychange",keepAwake);
