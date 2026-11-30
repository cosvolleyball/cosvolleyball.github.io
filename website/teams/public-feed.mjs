// Public publishable browser credentials, matching the main site's client.
// Never embed service_role credentials or privileged data in this module.
const PRODUCTION_CONFIG = {
  url: "https://mfumtentefcuysibknyl.supabase.co",
  publishableKey: "sb_publishable_JGD9JifuMwGF37U2SCxRig_PvgA8psg"
};
// A preview served from localhost or any nonproduction domain must NOT
// silently connect to the real COS Volleyball Supabase project.
// Explicitly set window.TEAMS_MANAGER_STAGING_CONFIG before this module
// runs in a temporary preview, using only a STAGING publishable key.
const productionHost = window.location.hostname === "cosvolleyball.github.io";
export const selectedConfig = productionHost
  ? PRODUCTION_CONFIG
  : window.TEAMS_MANAGER_STAGING_CONFIG;

// A broadcast only invalidates the view. Each consumer reads through its authorized RPC.
export function watchPublicChanges(client, refresh) {
  let timer, channel, lastSignal = 0;
  function signal() {
    if (document.hidden || timer) return;
    timer = setTimeout(() => {
      timer = null;
      lastSignal = Date.now();
      if (!document.hidden) refresh();
    }, Math.max(200, 1200 - (Date.now() - lastSignal)));
  }
  try {
    channel = client?.channel("teams-manager:public", {config:{private:false}})
      .on("broadcast", {event:"changed"}, signal)
      .subscribe(status => { if (status === "SUBSCRIBED") signal(); });
  } catch (error) {
    console.warn("Teams Manager live connection unavailable; polling remains enabled", error);
  }
  const poll = setInterval(() => { if (!document.hidden) refresh(); }, 8000);
  return () => {
    clearInterval(poll);
    clearTimeout(timer);
    if (channel) void client.removeChannel(channel);
  };
}
