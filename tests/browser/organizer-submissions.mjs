// Use the built Pages files with a local REST fixture. No hosted requests escape.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {webkit} from "playwright";

const root = process.argv[2] ?? "website";
const project = "mfumtentefcuysibknyl";
const fixtureHost = "qa.local";
const organizer = "91a28e7d-9ca7-4e4e-a237-7982862457c9";
const host = "5ef000f8-0c11-4a67-a2b3-a70f6424348b";
const pagePath = "https://" + fixtureHost + "/?dashboard=1";
const expire = Math.floor(Date.now()/1000)+3600;
const token = ["{}",JSON.stringify({sub:organizer,exp:expire}),"fixture"]
  .map(part=>Buffer.from(part).toString("base64url")).join(".");
const browser = await webkit.launch();

try {
  const page = await browser.newPage({viewport:{width:390,height:844},timezoneId:"Asia/Tokyo"});
  const rows = {events:new Map(),finance_transactions:new Map()};
  const attempts = {events:[],finance_transactions:[]};
  const releases = {};
  const rejected = new Set();
  const counts = {cancelled:0,deleted:0,checked:0};
  const errors = [];
  let loss = "";
  page.on("pageerror",error=>errors.push(error.message));
  await page.addInitScript(({key,session})=>{
    if (!localStorage.getItem(key)) localStorage.setItem(key,JSON.stringify(session));
  },{key:"sb-"+project+"-auth-token",session:{
    access_token:token,refresh_token:"fixture",expires_at:expire,user:{id:organizer}
  }});
  await page.route("**/*",async route=>{
    const request = route.request();
    const url = new URL(request.url());
    if (url.hostname === fixtureHost) {
      const file = url.pathname.slice(1) || "index.html";
      const types={html:"text/html",js:"text/javascript",mjs:"text/javascript",css:"text/css",woff2:"font/woff2"};
      return route.fulfill({contentType:types[file.split(".").pop()],body:await readFile(root+"/"+file)});
    }
    assert.equal(url.hostname,project+".supabase.co");
    const table = url.pathname.split("/").pop();
    const method = request.method();
    if (table === "organizers") return route.fulfill({json:{user_id:organizer}});
    if (table === "finance_hosts") return route.fulfill({json:[{id:host,name:"Fixture host"}]});
    if (table === "registrations") {
      if (method === "HEAD") {
        counts.checked++;
        return route.fulfill({status:200,headers:{"Content-Range":"0-0/1","Access-Control-Expose-Headers":"Content-Range"}});
      }
      assert.equal(method,"GET");
      return route.fulfill({json:[...rows.events.keys()].map(event_id=>({event_id,registration_status:"registered"}))});
    }
    if (table === "organizer_delete_open_gym_event") {
      const {p_event_id} = request.postDataJSON();
      assert.equal(rows.events.get(p_event_id).status,"cancelled");
      rows.events.delete(p_event_id);
      counts.deleted++;
      return route.fulfill({status:204});
    }
    const records = rows[table];
    if (records) {
      if (method === "POST") {
        const payload = request.postDataJSON();
        assert.match(payload.id,/^[0-9a-f-]{36}$/);
        attempts[table].push(payload.id);
        if (rejected.delete(table)) return route.fulfill({status:400,json:{message:"Fixture rejected the save"}});
        if (records.has(payload.id)) return route.fulfill({status:409,json:{code:"23505",message:"Duplicate id"}});
        records.set(payload.id,payload);
        if (loss === table) {
          await releases[table].promise;
          return route.abort("failed");
        }
        return route.fulfill({status:201});
      }
      const id = url.searchParams.get("id")?.slice(3);
      if (method === "PATCH") {
        assert.equal(table,"events");
        assert.deepEqual(request.postDataJSON(),{status:"cancelled"});
        records.get(id).status = "cancelled";
        counts.cancelled++;
        return route.fulfill({status:204});
      }
      const data = id ? [records.get(id)].filter(Boolean) : [...records.values()];
      return route.fulfill({json:data});
    }
    return route.fulfill({json:[]});
  });

  async function openEvent() {
    await page.locator("#create-event").click();
    await page.locator("#event-title").fill("Retry fixture");
    await page.locator("#event-date").fill("2031-01-14");
  }
  async function fillFinance() {
    await page.locator("#finance-host").selectOption(host);
    await page.locator("#finance-date").fill("2031-01-14");
    await page.locator("#finance-amount").fill("25.00");
    await page.locator("#finance-note").fill("Retry fixture");
  }
  async function openFinance() {
    await page.locator("#dashboard-tab-finance").click();
    await fillFinance();
  }
  async function exercise(table,formId,statusId,open) {
    const form = page.locator(formId);
    const button = form.locator("button[type=submit]");
    const status = page.locator(statusId);
    await open();
    rejected.add(table);
    await button.click();
    await status.getByText("Fixture rejected the save").waitFor();
    assert(await button.isEnabled());
    assert.equal(rows[table].size,0);

    loss = table;
    releases[table] = Promise.withResolvers();
    const first = page.waitForRequest(req=>req.method()==="POST" && new URL(req.url()).pathname.endsWith("/"+table));
    await form.evaluate(el=>{el.requestSubmit();el.requestSubmit();});
    await first;
    assert(await button.isDisabled());
    await page.waitForFunction(()=>document.querySelector("button[type=submit]:disabled"));
    assert.equal(attempts[table].length,2);
    loss = "";
    releases[table].resolve();
    await page.waitForFunction(id=>{
      const node=document.querySelector(id);
      return node.textContent && node.textContent!=="Saving…";
    },statusId);
    assert(await button.isEnabled());
    assert.equal(rows[table].size,1);

    // Reload the tab and resubmit the same fields. Conflict confirmation must
    // acknowledge the original write, without changing the committed record.
    await page.reload();
    await open();
    await button.click();
    if (table==="events") await page.locator("#event-editor-dialog").waitFor({state:"hidden"});
    else await status.getByText("Transaction saved.").waitFor();
    assert.equal(attempts[table][0],attempts[table][1]);
    assert.equal(attempts[table][1],attempts[table][2]);
    assert.equal(rows[table].size,1);

    // The same fields after a confirmed save represent a new deliberate write.
    if (table==="events") await open();
    else await fillFinance();
    await button.click();
    if (table==="events") await page.locator("#event-editor-dialog").waitFor({state:"hidden"});
    else await status.getByText("Transaction saved.").waitFor();
    assert.equal(rows[table].size,2);
    assert.notEqual(attempts[table][3],attempts[table][2]);
  }

  await page.goto(pagePath);
  await exercise("events","#event-form","#event-save-message",openEvent);
  const firstId = attempts.events[1];
  const card = page.locator('[data-admin-collapse-id="'+firstId+'"]');
  await card.locator("summary").click();
  const cancel = card.locator("[data-cancel-event]");
  let dialog = page.waitForEvent("dialog");
  const declined = cancel.click();
  const cancelPrompt = await dialog;
  assert.match(cancelPrompt.message(),/Existing registrations and payment records will remain/);
  await cancelPrompt.dismiss();
  await declined;
  assert.equal(counts.cancelled,0);
  dialog = page.waitForEvent("dialog");
  const cancelling = cancel.click();
  await (await dialog).accept();
  await cancelling;
  await page.locator("#notice").getByText(/Registration and payment records were retained/).waitFor();
  assert.equal(counts.cancelled,1);
  assert.equal(rows.events.size,2);

  await card.locator("[data-delete-event]").waitFor();
  dialog = page.waitForEvent("dialog");
  const deleting = card.locator("[data-delete-event]").click();
  const deletePrompt = await dialog;
  assert.match(deletePrompt.message(),/permanently delete 1 registration records/);
  assert.match(deletePrompt.message(),/This action cannot be undone/);
  await deletePrompt.accept();
  await deleting;
  await card.waitFor({state:"detached"});
  assert.deepEqual(counts,{cancelled:1,deleted:1,checked:1});

  await exercise("finance_transactions","#finance-entry-form","#finance-entry-feedback",openFinance);
  assert.deepEqual(errors,[]);
  console.log("PASS organizer event and ledger retries, intentional repeats, cancellation and guarded deletion");
} finally {
  await browser.close();
}
