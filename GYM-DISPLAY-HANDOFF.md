# Gym Display release

Production base `9bf6ddd`. Development branch `feature/gym-display`. [PR 15](https://github.com/cosvolleyball/cosvolleyball.github.io/pull/15) contains the application and reusable checks. This document stays on `docs/gym-display-handoff`.

## Changes

- `website/teams/display/{index.html,display.css,display.mjs,board.mjs}` renders the phone and TV board. Only the public snapshot and temporary-substitute reads reach PostgREST. The display uses the publishable key and an anonymous realtime client. No session credentials or persistent player cache are used.
- `website/teams/public-feed.mjs` shares Teams Manager configuration, throttled invalidations and visible-tab polling. The manager page, its script and stylesheet provide the entry link and use the same feed. The database owns scheduling, membership, results and transfers.
- The staging server includes the display assets. README, browser CI and Teams Manager runtime tests reflect the changes. `tests/browser/gym-display.mjs` verifies fixtures and layouts. `tests/browser/local-event.mjs` follows the disposable DB rehearsal from a third read-only display.

## Validation and resumption

From a fresh checkout use `git fetch origin && git switch --track origin/feature/gym-display`. In `tests` use `npm ci && npm test`. In `tests/browser` use `npm ci && npx playwright install chromium webkit`, then run `node smoke.mjs` and `node gym-display.mjs` with each of `TM_BROWSER=chromium` and `TM_BROWSER=webkit`. Set `GYM_SCREENSHOTS` to an output directory for the three 1920×1080 fixture screenshots. `python3 scripts/prepare_pages.py /tmp/gym-pages "$(git rev-parse HEAD)"` from the repo root prepares a new release tree. `GYM_WEBSITE=/tmp/gym-pages` runs the display tests against those versioned assets.

The browser scenarios include 4/5/6 teams and all three playing formats, uneven rosters, ready/playing/waiting/completed courts, asynchronous rounds, winners, temporary subs, changed memberships, rotation and session changes, recovery and fullscreen where available. Existing public data does not contain a numeric rotation sequence. The board uses the public rotation ID prefix. A display opened after a session ends sees the same public inactive state as before a session starts. Device wake lock and fullscreen depend on browser support. No physical TV was tested.

## Release candidate

Feature head `12ef540`. All nine team-count/format combinations passed in Chromium and WebKit on the branch. At 1920×1080, six teams with 9, 12 and 14 players each also fitted with at least 20px name type. The previous branch head passed all PR checks, including the local 25-player/three-browser Supabase rehearsal. The final CSS and layout test commit is awaiting its PR runs. The 47 registration and 56 Teams Manager regression checks passed, along with both Teams Manager smoke suites, both engines' Pages-artifact Gym Display tests, and the six two-site PWA scenarios. Representative four-, five- and six-team screenshots use fictional fixtures. To resume, check the PR head and every required check before merging. Then verify the Pages job and live navigation and public snapshot. No production changes have been made yet.
