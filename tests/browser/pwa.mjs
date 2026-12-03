// Exercise two Pages artifacts on the same origin. All Supabase requests use fixtures.
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {chromium, webkit} from 'playwright';

const [cosRoot, tournamentRoot] = process.argv.slice(2);
if (!tournamentRoot) throw new Error('Usage: node pwa.mjs COS_WEBSITE_DIR TOURNAMENT_DIST_DIR');
const prefix = '/tournament_builder/';
const types = {'.html':'text/html', '.css':'text/css', '.js':'text/javascript', '.mjs':'text/javascript',
  '.webmanifest':'application/manifest+json', '.svg':'image/svg+xml', '.png':'image/png', '.woff2':'font/woff2'};
const server = createServer(async (req,res) => {
  const pathname = new URL(req.url,'http://localhost').pathname;
  const tournament = pathname.startsWith(prefix);
  const root = path.resolve(tournament ? tournamentRoot : cosRoot);
  const part = pathname.slice(tournament ? prefix.length : 1);
  const file = path.join(root,part,pathname.endsWith('/') ? 'index.html' : '');
  try {
    if (!file.startsWith(root+path.sep)) throw new Error('Invalid asset path');
    const body = await readFile(file);
    res.writeHead(200,{'Content-Type':types[path.extname(file)] || 'application/octet-stream'}).end(body);
  } catch { res.writeHead(404).end(); }
});
await new Promise(resolve => server.listen(0,'127.0.0.1',resolve));
const origin = 'http://127.0.0.1:'+server.address().port;
const id = '11111111-1111-4111-8111-111111111111';
const event = {id,title:'Practice gym',description:'',venue:'Practice court',price_cents:100,
  spots_remaining:5,capacity:10,starts_at:'2030-01-01T20:00:00Z',ends_at:'2030-01-01T22:00:00Z'};
const user = {id,email:'organizer@example.test',aud:'authenticated',role:'authenticated'};
const token = ['{"alg":"HS256"}',JSON.stringify({sub:id,exp:Math.floor(Date.now()/1000)+3600}),'fixture']
  .map(s=>Buffer.from(s).toString('base64url')).join('.');

async function checkManifest(page, home) {
  const data = await page.evaluate(async () => {
    const url = document.querySelector('link[rel="manifest"]').href;
    const response = await fetch(url);
    const manifest = await response.json();
    const touch = document.querySelector('link[rel="apple-touch-icon"]').href;
    const icons = await Promise.all([...manifest.icons,{src:touch,sizes:'180x180'}].map(async icon => {
      const image = new Image();
      image.src = new URL(icon.src,url);
      await image.decode();
      return [icon.sizes,image.naturalWidth+'x'+image.naturalHeight];
    }));
    return {manifest,icons,mime:response.headers.get('content-type'),theme:document.querySelector('meta[name="theme-color"]').content,url};
  });
  assert.equal(data.url,origin+home+'manifest.webmanifest');
  assert.match(data.mime,/manifest\+json/);
  for (const key of ['id','start_url','scope']) assert.equal(data.manifest[key],home);
  assert.equal(data.manifest.display,'standalone');
  assert.equal(data.manifest.theme_color,data.theme);
  assert(data.manifest.name && data.manifest.short_name && data.manifest.background_color);
  assert.deepEqual(data.icons,[['192x192','192x192'],['512x512','512x512'],['180x180','180x180']]);
}

async function checkConnection(page, context) {
  await page.waitForLoadState('load');
  const banner = page.locator('.connection-status');
  await context.setOffline(true);
  await banner.waitFor({state:'visible'});
  await context.setOffline(false);
  await banner.waitFor({state:'hidden'});
}

async function run(browser, engine, width) {
  const context = await browser.newContext({viewport:{width,height:844},isMobile:width<500,hasTouch:width<500});
  const page = await context.newPage();
  page.setDefaultTimeout(7000);
  const errors=[], registrations=[], auth=[];
  page.on('pageerror',error=>errors.push(error.message));
  await context.route('**/*', route => {
    const req = route.request(), url = new URL(req.url());
    if (url.origin===origin) return route.continue();
    if (!url.hostname.endsWith('.supabase.co')) return route.abort();
    const name = url.pathname.split('/').pop();
    let json = [];
    if (name==='public_open_gym_events' || name==='private_open_gym_event') json=[event];
    if (name==='my_open_gym_registration') json=[{starts_at:event.starts_at,registration_status:'registered',event_title:event.title,player_name:'Test Player'}];
    if (name==='register_for_open_gym') { registrations.push(req.postDataJSON()); json={status:'registered'}; }
    if (name==='token') {auth.push(name); json={access_token:token,refresh_token:'fixture-refresh',token_type:'bearer',expires_in:3600,user};}
    if (name==='logout') auth.push(name);
    if (name==='organizers') json={user_id:id};
    return route.fulfill({json});
  });
  try {
    await page.goto(origin+'/?event='+id);
    await checkManifest(page,'/');
    await page.locator('[data-register]').first().click();
    await page.locator('#player-name').fill('Test Player');
    await page.locator('#player-email').fill('player@example.test');
    await context.setOffline(true);
    await page.locator('#submit-signup').click();
    await page.locator('#signup-error').getByText(/offline/).waitFor();
    await context.setOffline(false);
    assert.equal(registrations.length,0);
    await page.locator('#submit-signup').click();
    await page.locator('#registration-success-dialog[open]').waitFor();
    assert.equal(registrations.length,1);
    assert.equal(registrations[0].p_event_id,id);
    assert.equal(await page.locator('#calendar-google').getAttribute('target'),'_blank');
    assert.match(await page.locator('#calendar-google').getAttribute('rel'),/noopener/);

    await page.goto(origin+'/?manage='+id);
    await page.getByRole('heading',{name:'Manage registration'}).waitFor();
    await page.goto(origin+'/?invite='+id);
    await page.getByRole('heading',{name:event.title,exact:true}).waitFor();
    await page.getByRole('link',{name:'Tournaments',exact:true}).click();
    assert.equal(new URL(page.url()).pathname,prefix);
    assert.equal(await page.evaluate(()=>document.referrer),'');
    await checkManifest(page,prefix);
    const recoveringDirectory = page.waitForRequest(request => new URL(request.url()).pathname === '/rest/v1/tournaments');
    await checkConnection(page,context);
    await recoveringDirectory;
    const back=page.getByRole('link',{name:'Return to COS Volleyball'});
    assert(await back.isVisible());
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1));
    await page.locator('.topbar-actions button').click();
    await page.locator('#alpha-email').fill(user.email);
    await page.locator('#alpha-password').fill('fixture-password');
    await page.getByRole('dialog').locator('button[type=submit]').click();
    const cosTab = await context.newPage();
    await cosTab.goto(origin+'/?dashboard=1');
    await cosTab.locator('#admin-login').waitFor({state:'visible'});
    await cosTab.locator('#admin-email').fill(user.email);
    await cosTab.locator('#admin-password').fill('fixture-password');
    await cosTab.locator('#login-form button[type=submit]').click();
    await cosTab.locator('#admin-panel').waitFor({state:'visible'});
    assert.equal(await cosTab.evaluate(() => Object.keys(localStorage).filter(k => /^sb-.+-auth-token$/.test(k)).length), 2);
    await page.locator('button[title="Sign out"]').click();
    await cosTab.reload();
    await cosTab.locator('#admin-panel').waitFor({state:'visible'});
    await cosTab.locator('#dashboard-tab-finance').click();
    await cosTab.locator('#finance-status').getByText('Showing 0 recorded transactions.').waitFor();
    assert(await cosTab.evaluate(()=>document.documentElement.scrollWidth <= innerWidth));
    assert(await cosTab.locator('#finance-date').isVisible());
    await cosTab.close();
    await page.locator('.topbar-actions').getByRole('button',{name:'Organizer sign in'}).waitFor();
    await back.click();
    assert.equal(page.url(),origin+'/');
    const recoveringEvents = page.waitForRequest(request => new URL(request.url()).pathname.endsWith('/rpc/public_open_gym_events'));
    await checkConnection(page,context);
    await recoveringEvents;
    await page.locator('#organizer-link').click();
    await page.locator('#admin-panel').waitFor({state:'visible'});
    await page.locator('#signout').click();
    await page.locator('#admin-panel').waitFor({state:'hidden'});
    assert.deepEqual(auth,['token','token','logout','logout']);
    await page.goto(origin+'/teams/');
    await checkConnection(page,context);
    await checkManifest(page,'/');
    await page.getByRole('link',{name:'Tournaments',exact:true}).click();
    await back.waitFor();
    assert.equal(context.pages().length,1);
    assert.deepEqual(await page.evaluate(()=>caches.keys()),[]);
    assert.equal(await page.evaluate(async ()=>(await navigator.serviceWorker.getRegistrations()).length),0);
    assert.deepEqual(errors,[]);
    console.log('PASS',engine,width,'manifests, icons, navigation, registration, deep links, auth, offline/recovery');
  } finally {await context.close();}
}
try {
  for (const [engine,type] of Object.entries({chromium,webkit})) {
    if (process.env.TM_BROWSER && process.env.TM_BROWSER !== engine) continue;
    const browser=await type.launch();
    try {for (const width of (process.env.TM_WIDTH ? [Number(process.env.TM_WIDTH)] : [320,390,1280])) await run(browser,engine,width);}
    finally {await browser.close();}
  }
} finally {server.close();}
