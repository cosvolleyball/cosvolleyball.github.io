// All match slots and winners come directly from the published schedule.
const finished = game => ["completed","abandoned"].includes(game.status);
export function courtViews(games) {
  return [1,2].map(court => {
    const schedule = games.filter(g => g.court === court).sort((a,b) => a.round-b.round);
    let index = schedule.findIndex(g => !finished(g));
    if (index < 0) index = schedule.length-1;
    return {court,current:schedule[index],next:schedule[index+1],previous:schedule[index-1]};
  });
}

const esc = (text="") => String(text).replace(/[&<>"']/g, c => ({
  "&":"&amp;", "<":"&lt;", ">":"&gt;", '"':"&quot;", "'":"&#39;"
})[c]);
const statusText = {ready:"Ready to play",playing:"In progress",scheduled:"Waiting for results",completed:"Completed",abandoned:"Ended early"};
const sides = g => [g?.team_a_id,g?.team_b_id];
const hue = team => Math.min(6,Math.max(1,Number(team?.seed)||1));
const badge = team => team ? '<strong class="badge tone-'+hue(team)+'">'+esc(team.label)+'</strong>' : '<span class="pending">Opponent pending</span>';
const lookup = (teams,id) => teams.find(t => t.id===id);
const matchup = (teams,g) => sides(g).map(id=>badge(lookup(teams,id))).join('<span class="vs">vs</span>');

function teamDuty(team,courts,closed) {
  if (closed) return "Rotation finished";
  const relevant = courts.filter(c=>!team.court || team.court===c.court);
  for (const status of ["playing","ready","scheduled"]) {
    const view = relevant.find(c=>c.current?.status===status && sides(c.current).includes(team.id));
    if (view) return ({playing:"Playing",ready:"Ready",scheduled:"Waiting"})[status]+" · Court "+view.court;
  }
  if (relevant.every(c=>!c.current || finished(c.current))) return "Games finished";
  const unresolved = relevant.some(c=>c.current && !finished(c.current) && sides(c.current).some(id=>!id));
  return unresolved ? "Awaiting assignment" : "Resting";
}

function restForRound(teams,games,round,court) {
  const fixedCourts = teams.every(t=>t.court===1 || t.court===2);
  const matches = games.filter(g=>g.round===round && (!fixedCourts || g.court===court));
  if (!matches.length) return "";
  if (matches.some(g=>sides(g).some(id=>!id))) return "Resting teams pending";
  const resting=teams.filter(t=>(!fixedCourts || t.court===court) && !matches.some(g=>sides(g).includes(t.id)));
  return resting.length ? "Resting: "+resting.map(t=>esc(t.label)).join(", ") : "";
}

export function boardView(s,subs={},ended=false) {
  const name = s?.active ? s.event_title || "Volleyball session" : "Gym Display";
  const teams=s?.teams || [], games=s?.games || [];
  if (!s?.active || !s.rotation_id || !["published","completed","ended_early"].includes(s.rotation_status) || !teams.length) {
    const title = s?.active ? "Teams are being prepared" : ended ? "Session complete" : "No active session";
    return {name,rotation:"",html:'<section class="empty"><h2>'+title+'</h2><p>Published teams and court assignments will appear here automatically.</p></section>'};
  }
  const courts=courtViews(games);
  const closed=s.rotation_status!=="published" || (games.length>0 && games.every(finished));
  const rounds=[...new Set(courts.map(c=>c.current?.round).filter(Boolean))].sort();
  const round=closed ? (s.rotation_status==="ended_early"?"Rotation ended early":"Rotation complete")
    : (rounds.length>1?"Rounds ":"Round ")+rounds.join(" & ");
  const label = Number.isInteger(s.rotation_number) ? "Rotation " + s.rotation_number + " · " : "";
  const rotation = label + s.format + "v" + s.format + " · " + round;
  const temporary=new Map();
  const guests=new Map();
  for(const {current,court} of courts) {
    if(current && ["ready","playing"].includes(current.status)) {
      for(const sub of subs[current.id] || []) {
        temporary.set(sub.player_id,{team:lookup(teams,sub.team_id),court});
        const names=guests.get(sub.team_id) || [];
        names.push(sub.name);
        guests.set(sub.team_id,names);
      }
    }
  }
  const rosters=teams.map(t=>{
    const members=(t.players||[]).map(p=>{
      const assignment=temporary.get(p.id);
      const note=assignment?.team ? '<small>Sub for '+esc(assignment.team.label)+' · Court '+assignment.court+'</small>' : '';
      return '<li>'+esc(p.name)+note+'</li>';
    }).join("");
    const visitors=(guests.get(t.id)||[]).map(name=>'<li class="guest">'+esc(name)+' <small>Game sub</small></li>').join("");
    return '<article class="roster tone-'+hue(t)+'"><h3>'+esc(t.label)+'</h3><p class="duty">'+teamDuty(t,courts,closed)+'</p><ul>'+members+visitors+'</ul></article>';
  }).join("");
  const current=courts.map(({court,current:g,previous})=>{
    const detail=g && (g.winner_team_id ? g : previous);
    const winner=lookup(teams,detail?.winner_team_id);
    const outcome=winner ? '<p class="detail">Round '+detail.round+' winner · '+esc(winner.label)+'</p>' : '';
    return '<article class="court"><div class="court-head"><h3>Court '+court+'</h3><span class="status '+esc(g?.status)+'">'+(statusText[g?.status]||"Waiting")+'</span></div>'+
      (g?'<div class="match">'+matchup(teams,g)+'</div><div class="foot"><span>Round '+Number(g.round)+'</span>'+outcome+'</div>':'<p>Awaiting schedule</p>')+'</article>';
  }).join("");
  const upcoming=courts.map(view=>{
    const {court}=view;
    const next=closed ? null : view.next;
    const rest=next ? restForRound(teams,games,next.round,court) : "";
    return '<article class="up"><div class="court-head"><h3>Court '+court+'</h3>'+(next?'<span>Round '+Number(next.round)+'</span>':'')+'</div>'+
      (next?'<div class="match">'+matchup(teams,next)+'</div>'+(rest?'<p class="detail">'+rest+'</p>':''):'<p>No further game this rotation</p>')+'</article>';
  }).join("");
  return {name,rotation,html:'<section><h2>Team rosters</h2><div class="rosters" style="--teams:'+teams.length+'">'+rosters+'</div></section>'+
    '<section><h2>Current courts</h2><div class="courts">'+current+'</div></section>'+
    '<section><h2>Up next</h2><div class="courts">'+upcoming+'</div></section>'};
}
