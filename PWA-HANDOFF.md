# Two-site Home Screen release

COS Volleyball production uses `main`. Tournament Builder production uses `master`. Implementation is on `feature/pwa-standalone-navigation` in each repository, based on COS 5f6a077 and Tournament Builder 98bfacb. This handoff lives only on the COS planning branch `docs/pwa-development-handoff`.

Both sites have independent manifest identities, home pages, install icons, Apple metadata, reciprocal same-tab links and offline notices. Supabase requests bypass the HTTP cache and reject while the browser reports offline. There is no service worker, queued submission or database migration. Tournament Builder uses Vite's hashed bundles. COS Pages stamps code and CSS requests with the deployment SHA. The COS root manifest scope contains the tournament subpath by URL definition. The nested app has its own more specific scope and identity.

## Reproducing the checks

1. In each checkout run `git fetch origin` and check out the development branch. Compare it with `origin/main` (COS) or `origin/master` (tournament). Use Node 24.
2. In COS, run `cd tests && npm ci && npm test`. In `tests/browser`, run `npm ci`, `npx playwright install chromium webkit`, `npm test` and `TM_BROWSER=webkit npm test`. From the COS root, run `python3 scripts/prepare_pages.py /tmp/cos-pages "$(git rev-parse HEAD)"` with a fresh output directory.
3. In Tournament Builder, run `npm ci && npm test` and `VITE_SUPABASE_URL=https://fixture.supabase.co VITE_SUPABASE_PUBLISHABLE_KEY=fixture npm run build`. With Playwright available to the existing QA scripts, run `node qa/round-progression.mjs dist fixture` and `node qa/team-dashboard.mjs dist fixture`.
4. Use the SDK URL pinned in COS `website/app.js` to download the public ES module to `/tmp/cos-sdk.mjs`. In COS `tests/browser`, run `node pwa.mjs /tmp/cos-pages /absolute/path/to/tournament_builder/dist /tmp/cos-sdk.mjs`. The harness serves both artifacts on one localhost origin and intercepts all backend traffic.
5. Before release verify clean production diffs, matching tested feature heads and unchanged base commits. Merge both tested PRs, follow each repository's deploy.yml run, and fetch both live manifests, icons, HTML and referenced bundles. Exercise the two links and real anonymous reads. Use fixtures for writes.

6. For an actual desktop installation check, serve the COS Pages artifact at localhost with Tournament Builder’s built directory mounted beneath `/tournament_builder/`. Run `CHROME_BIN=/path/to/chrome xvfb-run -a node tests/browser/installed-apps.mjs http://127.0.0.1:4192` from the COS repository. It uses a temporary desktop profile and checks both simultaneous installations, standalone windows, launch URLs, and cross-site links.

## Completed release

| Repository | Production | Retained development branch head | Pull request and deployment |
| --- | --- | --- | --- |
| COS Volleyball | `main` at `9bf6ddd` | `a0a4fd7` | [PR 14](https://github.com/cosvolleyball/cosvolleyball.github.io/pull/14), [Pages](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/46460009218) |
| Tournament Builder | `master` at `4dbb3f9` | `a5d0505` | [PR 11](https://github.com/cosvolleyball/tournament_builder/pull/11), [Pages](https://github.com/cosvolleyball/tournament_builder/actions/runs/46459997326) |

Both PRs were squash-merged after joint validation. Each production tree matches its tested feature tree. Neither merge contains this handoff. There are no outstanding implementation steps.

## Validation

- The existing suites passed 47 COS registration and organizer checks, 56 Teams Manager tests and 59 Tournament Builder tests. Both browser engines passed the Teams Manager smoke suite, and the [full local Supabase rehearsal](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/46459343193) passed.
- Paired app tests passed in Chromium and WebKit at widths of 320, 390 and 1280 pixels. They exercised manifests, decoded icons, links in both directions, public registration, invitation and management links, organizer login and logout, offline rejection, reconnect and explicit retry. Both engines loaded updated assets in an existing browser context.
- The [desktop Chrome installation rehearsal](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/46458519968) installed both identities in one profile, launched each in standalone mode and followed both cross-site links.
- Six round progression and nine Find My Team scenarios passed with isolated data. Disconnected pool, single- and double-elimination score attempts did not reach the write RPC. Seven additional tournament landing, mobile scoring and organizer layout tests passed.
- Both Pages runs succeeded. Thirty-eight public files matched the expected release builds byte for byte. All three entry pages matched and both manifests returned the correct MIME type. Mobile WebKit exercised reciprocal links from the live pages and public Supabase reads. Find My Team rendered an active playoff division and navigated to its assigned matchup.
- No production data or database schema was changed for validation. Physical iPhone and Android installation, browser share menus and OS-specific app handoff were not exercised. GitHub Pages advertises a 10-minute normal HTTP cache window. Refreshing after it expires loads the updated entry document. An offline cold launch depends on the browser.
