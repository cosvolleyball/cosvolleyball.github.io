// Browser workflow test backed by the real migration in disposable PostgreSQL.
// A loopback-only adapter stands in for Supabase HTTP auth and Realtime transport.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { extname, resolve, sep } from "node:path";
import { promisify } from "node:util";
import { chromium, devices, webkit } from "playwright";

const db = process.env.PICKUP_TEST_DATABASE;
assert.match(db ?? "", /^pickup_/);
const root = resolve(process.env.PICKUP_TEST_SITE ?? new URL("../../website", import.meta.url).pathname);
const run = promisify(execFile);
const adminId = "75555555-5555-4555-8555-555555555555";
const strangerId = "76666666-6666-4666-8666-666666666666";
const literal = value => value == null ? "null" : "'" + String(value).replaceAll("'", "''") + "'";
const sql = async command => (await run("psql", ["-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db, "-c", command])).stdout.trim();
const authToken = id => {
  const segment = data => Buffer.from(JSON.stringify(data)).toString("base64url");
  return segment({ alg: "HS256", typ: "JWT" }) + "." +
    segment({ sub: id, exp: Math.floor(Date.now() / 1000) + 3600, role: "authenticated" }) + ".fixture";
};
const users = new Map([
  ["organizer@example.test", { id: adminId, token: authToken(adminId) }],
  ["visitor@example.test", { id: strangerId, token: authToken(strangerId) }],
]);
const authIds = new Map(Array.from(users.values(), u => [u.token,u.id]));
const channels = new Set();
const receipts = [];
let loseResponseTo = null;
let broadcasts = true;
let origin;
let browser;
let mobile;
let tv;
let dashboard;

function broadcast() {
  if (!broadcasts) return;
  for (const { socket, topic, array, joinRef } of channels) {
    const body = { event: "changed", type: "broadcast", payload: {} };
    socket.send(JSON.stringify(array ? [joinRef,null,topic,"broadcast",body] :
      { topic, event: "broadcast", payload: body, ref: null }));
  }
}

function json(res, status, data) {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(data === undefined ? undefined : JSON.stringify(data));
}

async function handle(req, res) {
  const path = new URL(req.url, "http://localhost").pathname;
  if (req.method === "POST" && path === "/auth/v1/token") {
    const credentials = JSON.parse(await body(req));
    const who = users.get(credentials.email);
    if (!who || credentials.password !== "test-only-password") {
      json(res, 400, { msg: "Invalid login credentials", error_code: "invalid_credentials" });
      return;
    }
    json(res, 200, {
      access_token: who.token, refresh_token: "fixture", expires_in: 3600, token_type: "bearer",
      user: { id: who.id, aud: "authenticated", email: credentials.email, user_metadata: {}, app_metadata: {} }
    });
    return;
  }
  if (req.method === "POST" && path === "/auth/v1/logout") {
    json(res, 204);
    return;
  }
  const route = path.match(/^\/rest\/v1\/rpc\/pickup_(read|action|directory|owned|signup_status|server_time)$/);
  if (req.method === "POST" && route) {
    const args = JSON.parse(await body(req));
    const uid = authIds.get(req.headers.authorization?.replace(/^Bearer /, "")) ?? "";
    const role = uid ? "authenticated" : "anon";
    const columns = {
      read: ["p_browser","p_offset","p_display"],
      directory: ["p_search","p_offset","p_mode","p_team"],
      owned: ["p_browser","p_offset"],
      signup_status: ["p_team","p_mode","p_players"],
      server_time: [],
      action: ["p_action","p_session_id","p_request_id","p_browser","p_payload"]
    }[route[1]];
    const values = columns.map(col => literal(col === "p_payload" ? JSON.stringify(args[col]) :
      col === "p_players" ? "{" + args[col].join(",") + "}" : args[col])).join(", ");
    try {
      const result = JSON.parse(await sql("set role " + role + "; set request.jwt.claim.sub=" + literal(uid) +
        "; select public.pickup_" + route[1] + "(" + values + ")"));
      if (route[1] === "action" && result.ok) {
        receipts.push({ action: args.p_action, id: args.p_request_id });
        broadcast();
      }
      json(res, 200, result);
    } catch (err) {
      const line = err.stderr?.match(/^ERROR:\s*(.*)/m)?.[1] ?? "Fixture RPC failed";
      json(res, 400, { code: "P0001", message: line });
    }
    return;
  }
  if (req.method !== "GET") {
    json(res, 404, {});
    return;
  }
  const file = resolve(root, "." + path + (path.endsWith("/") ? "index.html" : ""));
  if (!file.startsWith(root + sep)) {
    json(res, 404, {});
    return;
  }
  try {
    const bytes = await readFile(file);
    const type = { ".mjs":"text/javascript", ".js":"text/javascript", ".html":"text/html",
      ".css":"text/css", ".woff2":"font/woff2", ".svg":"image/svg+xml", ".png":"image/png" }[extname(file)];
    res.writeHead(200, { "Content-Type": type || "application/octet-stream" });
    res.end(bytes);
  } catch {
    json(res, 404, {});
  }
}

async function body(req) {
  const parts = [];
  for await (const chunk of req) parts.push(chunk);
  return Buffer.concat(parts).toString();
}

const server = createServer((req,res) => { void handle(req,res).catch(() => json(res, 500, { message:"Fixture request failed" })); });

async function context(options) {
  const ctx = await browser.newContext(options);
  await ctx.addInitScript(url => {
    window.PICKUP_STAGING_CONFIG = { url, publishableKey: "sb_publishable_test_only" };
  },origin);
  await ctx.route("**/*", route =>
    route.request().url().startsWith(origin + "/") ? route.continue() : route.abort());
  await ctx.routeWebSocket("**/realtime/v1/websocket*", socket => {
    let channel;
    socket.onMessage(raw => {
      const wire = JSON.parse(raw);
      const array = Array.isArray(wire);
      const [joinRef, ref, topic, event] = array ? wire : [null,wire.ref,wire.topic,wire.event];
      if (event === "phx_join") {
        channel = { socket, topic, array, joinRef: joinRef ?? ref };
        channels.add(channel);
      }
      if (["phx_join","heartbeat","phx_leave"].includes(event)) {
        const payload = { status: "ok", response: {} };
        socket.send(JSON.stringify(array ? [joinRef,ref,topic,"phx_reply",payload] :
          { topic,event:"phx_reply",payload,ref }));
      }
    });
    socket.onClose(() => { if (channel) channels.delete(channel); });
  });
  const page = await ctx.newPage();
  page.setDefaultTimeout(5000);
  return page;
}

const waitText = (page, selector, text, timeout = 5000) => page.waitForFunction(
  ({ selector, text }) => document.querySelector(selector)?.textContent.includes(text),
  { selector, text }, { timeout }
);
const button = (page, name) => page.getByRole("button", { name, exact:true });
const modal = page => page.getByRole("dialog");
const confirm = (page, label = "Confirm") => modal(page).getByRole("button", { name:label, exact:true }).click();

async function login(page, email) {
  await page.getByLabel("Email").fill(email);
  await page.getByLabel("Password").fill("test-only-password");
  await button(page,"Sign in").click();
}
const withinWidth = page => page.evaluate(() => document.documentElement.scrollWidth <= innerWidth);

if (await sql("select count(*) from pickup_internal.sessions") !== "0") throw new Error("Use a fresh isolated database.");
await sql("insert into auth.users(id) values (" + literal(adminId) + "),(" + literal(strangerId) + "); "
  + "insert into public.organizers(user_id) values (" + literal(adminId) + "); "
  + "with added as (insert into pickup_internal.players(first_name,last_name) "
  + "select 'Browser Player',lpad(n::text,2,'0') from generate_series(1,24) n returning id) "
  + "insert into pickup_internal.credentials select id,pickup_internal.hash_pin('0042',pepper) "
  + "from added cross join pickup_internal.settings; "
  + "update pickup_internal.players set nickname='Volley Ace' where first_name='Browser Player' and last_name='02'; "
  + "insert into pickup_internal.players(first_name,last_name) values ('<img src=x onerror=alert(1)>','Browser Fixture');");
try {
  await new Promise(done => server.listen(0,"127.0.0.1",done));
  origin = "http://127.0.0.1:" + server.address().port;
  browser = process.env.PICKUP_CHROMIUM_PATH
    ? await chromium.launch({ executablePath: process.env.PICKUP_CHROMIUM_PATH, args:["--no-sandbox"] })
    : await webkit.launch();
  mobile = await context({ ...devices["iPhone 13"], defaultBrowserType: undefined });
  dashboard = await context({ viewport: { width:1280, height:800 } });
  tv = await context({ viewport: { width:1920, height:1080 } });
  const errors = [];
  for (const p of [mobile, dashboard, tv]) p.on("pageerror", err => errors.push(err.message));

  const mobileReads = [];
  mobile.on("request", req => {
    if (/\/rpc\/pickup_(owned|directory)$/.test(req.url())) mobileReads.push(new URL(req.url()).pathname);
  });
  await mobile.addInitScript(() => {
    const currentTime = Date.now.bind(Date);
    Date.now = () => currentTime() - 25 * 60 * 60 * 1000;
  });
  await mobile.goto(origin + "/");
  assert.equal(await mobile.getByRole("link",{name:"Pickup",exact:true}).getAttribute("href"), "./pickup/");
  const organizerStyle = link => link.evaluate(element => {
    const style = getComputedStyle(element);
    return [style.borderColor,style.borderWidth,style.borderRadius,style.color,style.padding,style.fontSize,style.fontWeight];
  });
  const mainOrganizerStyle = await organizerStyle(mobile.getByRole("link",{name:"Organizer Login",exact:true}));
  await mobile.goto(origin + "/pickup/#players");
  await waitText(mobile,"#session-status","No active session");
  assert.equal(await mobile.title(),"Open Gym");
  assert.deepEqual(await mobile.locator(".pickup-tabs button").allTextContents(),["Queue","My Signups"]);
  assert.equal(await button(mobile,"Queue").getAttribute("aria-current"),"page");
  assert.equal(await mobile.getByRole("link",{name:"Events",exact:true}).count(),0);
  const organizerLink = mobile.getByRole("link",{name:"Organizer",exact:true});
  assert.equal(await organizerLink.getAttribute("href"),"organizer/");
  assert.deepEqual(await organizerStyle(organizerLink),mainOrganizerStyle);
  await button(mobile,"Register New Player").click();
  await modal(mobile).getByRole("heading",{name:"Register New Player"}).waitFor();
  await button(mobile,"Close dialog").click();
  assert.ok(await withinWidth(mobile));
  await tv.goto(origin + "/pickup/display/");
  await waitText(tv,"#session-status","No active session");

  await dashboard.goto(origin + "/pickup/organizer/");
  await login(dashboard,"visitor@example.test");
  await waitText(dashboard,"#pickup-content","account is not an organizer");
  assert.equal(await button(dashboard,"Start session").count(),0);
  await button(dashboard,"Sign out").click();
  await login(dashboard,"organizer@example.test");
  await dashboard.evaluate(() => {
    const currentTime = Date.now.bind(Date);
    Date.now = () => currentTime() + 11 * 60 * 1000;
  });
  await button(dashboard,"Start session").click();
  await confirm(dashboard);
  await waitText(dashboard,"#session-status","Registration open");
  await waitText(mobile,"#session-status","Registration open",3000);
  assert.equal(await mobile.locator(".pickup-team").count(),4);

  await mobile.getByRole("button",{name:"Add players",exact:true}).first().click();
  await mobile.getByLabel("Search by name or nickname").fill("Browser Fixture");
  await waitText(mobile,"#choices","<img src=x onerror=alert(1)>");
  assert.equal(await mobile.locator("#choices img").count(),0);
  await modal(mobile).getByRole("button",{name:"Register New Player",exact:true}).click();
  await modal(mobile).getByRole("heading",{name:"Register New Player"}).waitFor();
  assert.equal(await mobile.locator("#selection-search").count(),0);
  const profile = modal(mobile);
  await profile.getByLabel("First name").fill("Mobile");
  assert.equal(await profile.getByLabel("Last name (optional)").getAttribute("required"),null);
  assert.equal(await profile.getByLabel("Personal PIN",{exact:true}).getAttribute("inputmode"),"numeric");
  assert.equal(await profile.getByLabel("Personal PIN",{exact:true}).getAttribute("type"),"password");
  await profile.getByLabel("Personal PIN",{exact:true}).fill("0031");
  await profile.getByLabel("Confirm personal PIN").fill("0032");
  await confirm(mobile,"Send request");
  await waitText(mobile,"#form-message","PINs must match");
  await profile.getByLabel("Confirm personal PIN").fill("0031");
  const readsBeforeRequest = mobileReads.length;
  let clockReads = 0;
  const clockRoute = origin + "/rest/v1/rpc/pickup_server_time";
  const profileActionRoute = origin + "/rest/v1/rpc/pickup_action";
  await mobile.route(clockRoute, async route => {
    if (++clockReads === 1) await route.fulfill({status:503,body:"Clock unavailable"});
    else await route.fallback();
  });
  await confirm(mobile,"Send request");
  await waitText(mobile,"#form-message","Could not reach Open Gym to start this request");
  assert.equal(receipts.filter(r => r.action === "request_profile").length,0);
  await mobile.route(profileActionRoute, async route => {
    const completed = await route.fetch();
    assert.equal((await completed.json()).ok,true);
    await route.abort("failed");
  }, { times:1 });
  await confirm(mobile,"Send request");
  await waitText(mobile,"#form-message","Could not confirm the request");
  await confirm(mobile,"Send request");
  await waitText(mobile,"#pickup-message","Request sent");
  const profileRetries = receipts.filter(r => r.action === "request_profile");
  assert.equal(profileRetries.length,2);
  assert.equal(profileRetries[0].id,profileRetries[1].id);
  assert.equal(clockReads,2);
  await mobile.unroute(clockRoute);
  await button(dashboard,"Player Requests (1)").click();
  await waitText(dashboard,"#directory-results","Mobile");
  await button(dashboard,"Approve").click();
  await button(dashboard,"Player Requests (0)").waitFor();
  assert.equal(await modal(dashboard).isVisible(),false);
  // Public intake itself does not change the approved directory. Organizer approval does.
  const directoryReads = mobileReads.slice(readsBeforeRequest);
  assert.ok(directoryReads.length <= 1, directoryReads);
  assert.equal(receipts.filter(r => r.action === "approve_profile").length,1);
  await button(dashboard,"Player Directory").click();
  await dashboard.getByLabel("Search by name or nickname").fill("Mobile");
  await dashboard.locator("#directory-results li").filter({hasText:"Mobile"}).getByRole("button",{name:"Edit",exact:true}).click();
  await modal(dashboard).getByLabel("Last name (optional)").fill("Guest");
  await confirm(dashboard);
  await waitText(dashboard,"#directory-results","Mobile Guest");
  await dashboard.locator("#directory-results li").filter({hasText:"Mobile Guest"}).getByRole("button",{name:"Edit",exact:true}).click();
  await modal(dashboard).getByLabel("Last name (optional)").fill("");
  await confirm(dashboard);
  await dashboard.locator('#directory-results').getByText("Mobile",{exact:true}).waitFor();

  await button(mobile,"Register New Player").click();
  await profile.getByLabel("First name").fill("Mobile");
  await profile.getByLabel("Personal PIN",{exact:true}).fill("0036");
  await profile.getByLabel("Confirm personal PIN").fill("0036");
  await confirm(mobile,"Send request");
  await waitText(mobile,"#pickup-message","Request sent");
  await button(dashboard,"Player Requests (1)").click();
  await waitText(dashboard,"#directory-results","Similar names: Mobile");
  await button(dashboard,"Approve").click();
  await waitText(dashboard,"#pickup-message","Add a distinguishing nickname");
  assert.equal(await modal(dashboard).isVisible(),false);
  await button(dashboard,"Edit and approve").click();
  await modal(dashboard).getByLabel("Nickname (optional)").fill("Test nickname");
  assert.equal(await modal(dashboard).locator("input[type=password]").count(),0);
  await confirm(dashboard);
  await button(dashboard,"Player Requests (0)").waitFor();

  const team = mobile.locator("article").filter({ has:mobile.getByRole("heading",{name:"Team 3",exact:true}) });
  await team.getByRole("button",{name:"Add players"}).click();
  await modal(mobile).getByRole("checkbox",{name:"Browser Player 01",exact:true}).check();
  const playerSearch = modal(mobile).getByLabel("Search by name or nickname");
  // A profile edit refreshes both the picker and a selection outside the current results.
  await playerSearch.fill("Browser Player 01");
  await modal(mobile).getByRole("checkbox",{name:"Browser Player 01",exact:true}).waitFor();
  await button(dashboard,"Player Directory").click();
  await dashboard.getByLabel("Search by name or nickname").fill("Browser Player 01");
  const firstPlayerProfile = dashboard.locator("#directory-results li").filter({hasText:"Browser Player 01"});
  await firstPlayerProfile.getByRole("button",{name:"Edit",exact:true}).click();
  await modal(dashboard).getByLabel("Nickname (optional)").fill("Steady Set");
  await confirm(dashboard);
  await waitText(mobile,"#choices","No eligible players match");
  await button(mobile,"Remove Steady Set").waitFor();
  await waitText(dashboard,"#directory-results","Steady Set");
  assert.equal(await button(mobile,"Remove Browser Player 01").count(),0);
  assert.equal(await modal(mobile).getByRole("checkbox",{name:"Browser Player 01",exact:true}).count(),0);

  await modal(mobile).getByRole("button",{name:"Register New Player",exact:true}).click();
  await firstPlayerProfile.getByRole("button",{name:"Edit",exact:true}).click();
  await modal(dashboard).getByLabel("Nickname (optional)").fill("");
  await confirm(dashboard);
  await button(mobile,"Back to signup").click();
  assert.equal(await playerSearch.inputValue(),"Browser Player 01");
  await button(mobile,"Remove Browser Player 01").waitFor();
  assert.ok(await modal(mobile).getByRole("checkbox",{name:"Browser Player 01",exact:true}).isChecked());
  assert.equal(await button(mobile,"Remove Steady Set").count(),0);
  await playerSearch.fill("Browser Player 02");
  await waitText(mobile,"#choices","No eligible players match");
  await playerSearch.fill("Volley Ace");
  const secondPlayer = modal(mobile).getByRole("checkbox",{name:"Volley Ace",exact:true});
  await secondPlayer.check();
  await button(mobile,"Remove Volley Ace").click();
  assert.equal(await secondPlayer.isChecked(),false);
  await secondPlayer.check();
  await mobile.route("**/rest/v1/rpc/pickup_action", async route => {
    if (loseResponseTo === route.request().postDataJSON().p_action) {
      loseResponseTo = null;
      const completed = await route.fetch();
      assert.equal((await completed.json()).ok,true);
      await route.abort("failed");
      return;
    }
    await route.fallback();
  });
  loseResponseTo = "join";
  await confirm(mobile,"Confirm signup");
  await waitText(mobile,"#form-message","Could not confirm");
  await confirm(mobile,"Confirm signup");
  await waitText(mobile,"#pickup-message","Signup saved");
  const joins = receipts.filter(r => r.action === "join");
  assert.equal(joins.length,2);
  assert.equal(joins[0].id,joins[1].id);
  await waitText(mobile,"#pickup-content","Volley Ace");
  await waitText(tv,"#pickup-content","Volley Ace",3000);
  for (const page of [mobile,tv]) {
    assert.ok(!(await page.locator("#pickup-content").textContent()).includes("Browser Player 02"));
  }
  await button(mobile,"Add substitute").click();
  const substitute = modal(mobile).getByRole("radio",{name:"Browser Player 03",exact:true});
  await substitute.check();
  await modal(mobile).getByRole("button",{name:"Register New Player",exact:true}).click();
  await mobile.keyboard.press("Escape");
  await button(mobile,"Remove Browser Player 03").waitFor();
  assert.ok(await substitute.isChecked());
  await button(mobile,"Close dialog").click();

  assert.ok(!mobileReads.some(path => path.endsWith("pickup_owned")));
  await button(mobile,"My Signups").click();
  await waitText(mobile,"#pickup-content","Volley Ace");
  assert.ok(mobileReads.some(path => path.endsWith("pickup_owned")));
  assert.equal(await button(mobile,"Leave team").count(),2);
  assert.ok(await withinWidth(mobile));

  const other = await context({ viewport:{width:390,height:844} });
  await other.goto(origin + "/pickup/#mine");
  await waitText(other,"#pickup-content","No signups on this browser");
  await button(other,"Manage a signup with a personal PIN").click();
  await modal(other).getByRole("radio",{name:"Browser Player 01",exact:true}).check();
  await modal(other).getByLabel("Action").selectOption("move");
  await modal(other).locator("#target-team").waitFor();
  assert.equal(await modal(other).locator("#target-team option").filter({hasText:/^Team 3 ·/}).count(),0);
  await modal(other).locator("#target-team").selectOption({label:"Team 1 · 6 open"});
  await modal(other).getByLabel("Your personal PIN").fill("0042");
  await confirm(other);
  await waitText(other,"#pickup-content","Browser Player 01");
  assert.equal(await button(other,"Leave team").count(),1);
  await waitText(mobile,"#pickup-content","Volley Ace");
  await mobile.waitForFunction(() => !document.querySelector("#pickup-content").textContent.includes("Browser Player 01"));

  await button(dashboard,"Queue Management").click();
  await button(dashboard,"Pause queue").click();
  await confirm(dashboard);
  await waitText(mobile,"#session-status","Queue paused",3000);
  assert.equal(await button(mobile,"Leave team").isDisabled(),true);
  assert.equal(await tv.locator("button, input, select").count(),0);
  assert.ok(await tv.evaluate(() => document.documentElement.scrollHeight <= innerHeight));
  broadcasts = false;
  await mobile.context().setOffline(true);
  await mobile.evaluate(() => window.dispatchEvent(new Event("offline")));
  await mobile.getByText("Offline. Reconnect for live updates.").waitFor({state:"visible"});
  await button(dashboard,"Resume queue").click();
  await confirm(dashboard);
  await waitText(dashboard,"#session-status","Registration open");
  await mobile.context().setOffline(false);
  await mobile.evaluate(() => window.dispatchEvent(new Event("online")));
  await waitText(mobile,"#session-status","Registration open",3000);
  await mobile.getByText("Offline. Reconnect for live updates.").waitFor({state:"hidden"});

  broadcasts = true;
  async function addPlayers(teamHeading, names) {
    await dashboard.locator("article").filter({
      has:dashboard.getByRole("heading",{name:teamHeading,exact:true})
    }).getByRole("button",{name:"Add players",exact:true}).click();
    for (const n of names) {
      const label = "Browser Player " + String(n).padStart(2,"0");
      await modal(dashboard).getByRole("checkbox",{name:label,exact:true}).check();
    }
    await confirm(dashboard,"Confirm signup");
    await modal(dashboard).waitFor({state:"hidden"});
  }
  await addPlayers("Up Next · Team 1",[3,4,5,6,7]);
  await addPlayers("Team 4",[8]);
  await addPlayers("Team 5",[9]);
  await waitText(tv,"#pickup-content","Waiting 3 · Team 5",3000);
  assert.equal(await tv.locator("article").count(),4);
  assert.equal(await tv.locator('article[data-front="true"] li').count(),6);
  assert.ok(await tv.evaluate(() => document.documentElement.scrollHeight <= innerHeight));

  await button(mobile,"Queue").click();
  await button(mobile,"Next Team").click();
  const sharedPin = modal(mobile).getByLabel("Shared Open Gym PIN");
  assert.equal(await sharedPin.getAttribute("inputmode"),"numeric");
  await sharedPin.fill("6789");
  await confirm(mobile);
  await waitText(tv,"#pickup-content","Up Next · Team 3",3000);
  await button(mobile,"Previous Team").click();
  await modal(mobile).getByLabel("Shared Open Gym PIN").fill("6789");
  broadcasts = false;
  await button(dashboard,"Add empty team").click();
  await confirm(dashboard);
  await modal(dashboard).waitFor({state:"hidden"});
  await confirm(mobile);
  await waitText(mobile,"#form-message","current target is Team 1");
  assert.equal(await modal(mobile).getByRole("button",{name:"Confirm",exact:true}).isDisabled(),true);
  await mobile.keyboard.press("Escape");
  await button(mobile,"Previous Team").click();
  await modal(mobile).getByLabel("Shared Open Gym PIN").fill("6789");
  broadcasts = true;
  await confirm(mobile);
  await waitText(tv,"#pickup-content","Up Next · Team 1",3000);

  // Capacity and eligibility can change while the player request form is open.
  // Returning restores the same team, then reconnects if the availability check fails.
  const team3 = mobile.locator("article").filter({ has:mobile.getByRole("heading",{name:"Team 3",exact:true}) });
  await team3.getByRole("button",{name:"Add players"}).click();
  await modal(mobile).getByRole("checkbox",{name:"Browser Player 10",exact:true}).check();
  await modal(mobile).getByRole("checkbox",{name:"Browser Player 11",exact:true}).check();
  await modal(mobile).getByRole("checkbox",{name:"Browser Player 12",exact:true}).check();
  await modal(mobile).getByRole("button",{name:"Register New Player",exact:true}).click();
  broadcasts = false;
  await addPlayers("Team 3",[12,13,14,15]);
  const availabilityRoute = origin + "/rest/v1/rpc/pickup_signup_status";
  let availabilityReads = 0;
  let releaseAvailability;
  const availabilityGate = new Promise(resolve => { releaseAvailability = resolve; });
  await mobile.route(availabilityRoute, async route => {
    if (++availabilityReads === 1) {
      await route.fulfill({status:503,body:"Availability unavailable"});
      return;
    }
    await availabilityGate;
    await route.fallback();
  });
  await button(mobile,"Back to signup").click();
  await waitText(mobile,"#chosen","3 selected · Availability unverified");
  assert.equal(await modal(mobile).getByRole("button",{name:"Confirm signup",exact:true}).isDisabled(),true);
  await mobile.evaluate(() => window.dispatchEvent(new Event("online")));
  await waitText(mobile,"#chosen","Checking availability");
  assert.equal(await modal(mobile).getByRole("button",{name:"Confirm signup",exact:true}).isDisabled(),true);
  releaseAvailability();
  await waitText(mobile,"#chosen","2 of 1 selected");
  assert.equal(availabilityReads,2);
  assert.equal(await button(mobile,"Remove Browser Player 12").count(),0);
  assert.equal(await button(mobile,"Remove Browser Player 10").count(),1);
  assert.equal(await button(mobile,"Remove Browser Player 11").count(),1);
  await mobile.unroute(availabilityRoute);
  assert.equal(await modal(mobile).getByRole("button",{name:"Confirm signup",exact:true}).isDisabled(),true);
  await button(mobile,"Remove Browser Player 11").click();
  broadcasts = true;
  await confirm(mobile,"Confirm signup");
  await waitText(mobile,"#pickup-message","Signup saved");
  await addPlayers("Team 4",[11,16,17,18,19]);
  await addPlayers("Team 5",[20,21,22,23,24]);
  await sql("update pickup_internal.players set first_name=repeat('W',59)||right(last_name,1), " +
    "last_name=repeat('M',58)||last_name, nickname=repeat('W',58)||last_name " +
    "where first_name='Browser Player';");
  broadcast();
  await waitText(tv,"#pickup-content","WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW");
  await tv.waitForFunction(() => {
    const cards = [...document.querySelectorAll("article.pickup-team")];
    return cards.length === 4 && cards.every(card => {
      const rows = [...card.querySelectorAll(".pickup-roster li")];
      return rows.length === 6 && rows.every(row => {
        const name = row.firstElementChild;
        const bounds = name.getBoundingClientRect();
        const cardBounds = card.getBoundingClientRect();
        return bounds.bottom <= cardBounds.bottom && bounds.right <= cardBounds.right &&
          name.scrollHeight <= row.clientHeight && name.scrollWidth <= row.clientWidth;
      });
    });
  });

  await button(dashboard,"Close registrations").click();
  await confirm(dashboard);
  await button(dashboard,"End session").click();
  const organizerTwo = await context({ viewport:{width:1280,height:800} });
  await organizerTwo.goto(origin + "/pickup/organizer/");
  await login(organizerTwo,"organizer@example.test");
  await button(organizerTwo,"Reopen registrations").click();
  await confirm(organizerTwo);
  await button(organizerTwo,"Close registrations").click();
  await confirm(organizerTwo);
  await waitText(dashboard,"#form-message","The queue changed");
  assert.equal(await modal(dashboard).getByRole("button",{name:"Confirm end session",exact:true}).isDisabled(),true);
  await dashboard.keyboard.press("Escape");
  await button(dashboard,"End session").click();
  await confirm(dashboard,"Confirm end session");
  await waitText(dashboard,"#session-status","No active session");
  await button(dashboard,"Sign out").click();
  await waitText(dashboard,"#pickup-content","Organizer sign-in");
  assert.deepEqual(errors,[]);
  console.log("Open Gym browser workflows passed at mobile, desktop and 1080p, including authorization, live refresh, reconnect and response-loss retry.");
} finally {
  await browser?.close();
  server.close();
  await sql("delete from pickup_internal.sessions; delete from pickup_internal.limits; "
    + "delete from pickup_internal.requests where first_name='Mobile'; "
    + "delete from pickup_internal.players where first_name in ('Browser Player','Mobile','<img src=x onerror=alert(1)>') or first_name like 'WWWWWWWW%'; "
    + "delete from public.organizers where user_id=" + literal(adminId) + "; "
    + "delete from auth.users where id in (" + literal(adminId) + "," + literal(strangerId) + ");");
}
