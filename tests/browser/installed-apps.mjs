// Run against two staged Pages builds on localhost with a full desktop Chrome.
import assert from 'node:assert/strict';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {chromium} from 'playwright';

const origin = new URL(process.argv[2]).origin;
assert(['localhost','127.0.0.1'].includes(new URL(origin).hostname));
const profile = await mkdtemp(path.join(tmpdir(),'volleyball-pwa-'));
const context = await chromium.launchPersistentContext(profile,{
  executablePath:process.env.CHROME_BIN, headless:false,
  args:['--host-resolver-rules=MAP *.supabase.co ~NOTFOUND, MAP esm.sh ~NOTFOUND']
});
try {
  const inspector = context.pages()[0];
  const cdp = await context.newCDPSession(inspector);
  const homes = ['/', '/tournament_builder/'];
  for (const home of homes) {
    const manifestId = origin+home;
    await inspector.goto(manifestId);
    const manifest = await cdp.send('Page.getAppManifest');
    assert.deepEqual(manifest.errors,[]);
    assert.equal(JSON.parse(manifest.data).id,home);
    await cdp.send('PWA.install',{manifestId,installUrlOrBundleUrl:manifestId});
    await cdp.send('PWA.changeAppUserSettings',{manifestId,displayMode:'standalone'});
    console.log('Installed',manifestId);
  }
  for (const home of homes) {
    const opened = context.waitForEvent('page');
    await cdp.send('PWA.launch',{manifestId:origin+home});
    const app = await opened;
    await app.waitForURL(origin+home);
    assert(await app.evaluate(()=>matchMedia('(display-mode: standalone)').matches));
    const destination = home==='/' ? '/tournament_builder/' : '/';
    const label = home==='/' ? 'Tournaments' : 'Return to COS Volleyball';
    await app.getByRole('link',{name:label,exact:true}).click();
    // Chrome can hand navigation to another installed app window.
    await inspector.waitForTimeout(100);
    const until = Date.now()+10000;
    while (!context.pages().some(p=>p!==inspector && p.url()===origin+destination) && Date.now()<until)
      await new Promise(resolve=>setTimeout(resolve,100));
    assert(context.pages().some(p=>p!==inspector && p.url()===origin+destination));
    console.log('Standalone launch and link passed',home,'to',destination);
    for (const p of context.pages()) if (p!==inspector) await p.close();
  }
} finally {
  await context.close();
  await rm(profile,{recursive:true,force:true});
}
