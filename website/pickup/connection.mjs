import { createClient } from "../vendor/supabase-js-2.119.2.mjs";
import { liveFetch } from "../connection.mjs";

const production = {
  url: 'https://mfumtentefcuysibknyl.supabase.co',
  publishableKey: 'sb_publishable_JGD9JifuMwGF37U2SCxRig_PvgA8psg'
};
const config = location.hostname === 'cosvolleyball.github.io' ? production : window.PICKUP_STAGING_CONFIG;

export function openConnection(authenticated, detectSessionInUrl = authenticated) {
  if (!config) return null;
  const auth = authenticated ? { detectSessionInUrl } : {
    persistSession: false, autoRefreshToken: false, detectSessionInUrl: false,
    storageKey: 'cos-pickup-anonymous'
  };
  return createClient(config.url, config.publishableKey, { auth, global: { fetch: liveFetch } });
}

export function browserToken() {
  const key = 'cos-pickup-owner-v1';
  const fresh = () => Array.from(crypto.getRandomValues(new Uint8Array(32)), n => n.toString(16).padStart(2, '0')).join('');
  try {
    const saved = localStorage.getItem(key);
    if (/^[0-9a-f]{64}$/.test(saved ?? '')) return saved;
    const token = fresh();
    localStorage.setItem(key, token);
    return token;
  } catch {
    // The personal PIN still works when a private browser does not allow durable storage.
    return fresh();
  }
}

export function watch(client, refresh) {
  let delayed;
  let interval;
  let lastSignal = 0;
  const check = () => { if (!document.hidden && navigator.onLine) refresh(); };
  function invalidate() {
    if (document.hidden || delayed) return;
    delayed = setTimeout(() => {
      delayed = undefined;
      lastSignal = Date.now();
      check();
    }, Math.max(150, 900 - (Date.now() - lastSignal)));
  }
  function poll(ms) {
    clearInterval(interval);
    interval = setInterval(check, ms);
  }
  poll(8000);
  let channel;
  try {
    channel = client.channel('pickup:public', { config: { private: false } })
      .on('broadcast', { event: 'changed' }, invalidate)
      .subscribe(status => {
        if (status === 'SUBSCRIBED') invalidate();
        poll(status === 'SUBSCRIBED' ? 15000 : 8000);
      });
  } catch {
    // Polling remains active if a websocket can't be opened.
  }
  window.addEventListener('online', check);
  window.addEventListener('pageshow', check);
  document.addEventListener('visibilitychange', check);
  return () => {
    clearInterval(interval);
    clearTimeout(delayed);
    window.removeEventListener('online', check);
    window.removeEventListener('pageshow', check);
    document.removeEventListener('visibilitychange', check);
    if (channel) void client.removeChannel(channel);
  };
}
