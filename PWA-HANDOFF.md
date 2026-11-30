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

## Release candidates

COS PR #14 at a0a4fd7 and Tournament Builder PR #11 at a5d0505 are awaiting the final disposable Supabase rehearsal. In the event of interruption, check each PR head and CI status, and resume from step 5. The deployment branches still serve their previous releases. Standalone desktop installation passed in [GitHub Actions](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/46458519968). Both engines passed the six paired 320/390/1280 px scenarios and the warm-cache update check. COS passed 47 registration and 56 team tests plus both browser smoke suites. Tournament Builder passed 59 tests, the production build, 6 round progression and 9 dashboard scenarios. Offline score and registration attempts made no writes and explicit online retries worked. The 7 additional mobile/desktop landing and organizer scenarios passed. No physical iPhone or Android installation has been exercised.
