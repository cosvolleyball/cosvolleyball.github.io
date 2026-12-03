// Run against the prepared Pages directory. All registration requests are mocked.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {webkit} from "playwright";

const root = process.argv[2] ?? "website";
const browser = await webkit.launch();
try {
  const page = await browser.newPage({viewport:{width:390,height:844}, isMobile:true, hasTouch:true});
  await page.addInitScript(() => {
    window.attempts = 0;
    window.client = {
      auth: {
        getSession: async () => ({data:{session:null}}),
        onAuthStateChange: () => {},
      },
      rpc: async (name, args) => {
        if (name === "public_open_gym_events") return {data:[{
          id:"6e4249d2-c2a6-424e-ad34-f9d2f59334ed", title:"Fixture Open Gym", venue:"Gym", status:"published",
          starts_at:"2030-01-15T00:00:00Z", ends_at:"2030-01-15T02:00:00Z",
          price_cents:500, capacity:20, spots_remaining:12,
        }]};
        if (name !== "register_for_open_gym") return {data:[]};
        if (!args.p_request_id) throw new Error("Missing registration request ID");
        const original = sessionStorage.getItem("fixture-committed");
        if (original && original !== args.p_request_id) throw new Error("duplicate registration");
        sessionStorage.setItem("fixture-committed", args.p_request_id);
        if (!original && ++window.attempts === 1) await new Promise((_, reject) => {
          window.failRegistration = () => reject(new Error("Connection interrupted"));
        });
        return {data:{status:"registered"}};
      }
    };
  });
  await page.route("**/*", async route => {
    const url = new URL(route.request().url());
    if (url.hostname === "qa.local" && url.pathname === "/vendor/supabase-js-2.119.2.mjs") return route.fulfill({
      contentType:"text/javascript", body:"export const createClient = () => window.client;",
    });
    if (url.hostname !== "qa.local") return route.abort();
    const file = url.pathname.slice(1) || "index.html";
    const types = {html:"text/html",js:"text/javascript",mjs:"text/javascript",css:"text/css",woff2:"font/woff2",webmanifest:"application/manifest+json"};
    return route.fulfill({contentType:types[file.split(".").pop()],body:await readFile(root+"/"+file)});
  });
  await page.goto("https://qa.local/?event=6e4249d2-c2a6-424e-ad34-f9d2f59334ed");
  await page.locator("[data-register]").first().click();
  await page.locator("#player-name").fill("Test Player");
  await page.locator("#player-email").fill("player@example.invalid");
  const oldKey = "cos-registration:6e4249d2-c2a6-424e-ad34-f9d2f59334ed:player@example.invalid";
  await page.evaluate(key => sessionStorage.setItem(key, "6a647b7e-761b-490a-8b81-b04865634aaa"), oldKey);
  await page.locator("#signup-form").evaluate(form => {
    form.requestSubmit();
    form.requestSubmit();
  });
  await page.waitForFunction(() => window.attempts === 1);
  assert.equal(await page.evaluate(() => sessionStorage.getItem("fixture-committed")), "6a647b7e-761b-490a-8b81-b04865634aaa");
  assert.equal(await page.evaluate(() => Object.keys(sessionStorage).some(key => key.includes("@"))), false);
  assert(await page.locator("#submit-signup").isDisabled());
  await page.keyboard.press("Escape");
  assert(await page.locator("#signup-dialog").isVisible());
  await page.evaluate(() => window.failRegistration());
  await page.getByText("Connection interrupted",{exact:true}).waitFor();
  assert(await page.locator("#submit-signup").isEnabled());
  await page.reload();
  await page.locator("[data-register]").first().click();
  await page.locator("#player-name").fill("Test Player");
  await page.locator("#player-email").fill("player@example.invalid");
  await page.locator("#submit-signup").click();
  await page.locator("#registration-success-dialog").waitFor({state:"visible"});
  assert.equal(await page.evaluate(() => window.attempts),0);
  console.log("PASS registration duplicate guard, pending dialog and recovered receipt after lost response and reload");
} finally {
  await browser.close();
}
