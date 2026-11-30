# Two-site PWA release

Both production sites responded successfully. COS main starts at 5f6a077 and Tournament Builder master at 98bfacb. Both development branches are named `feature/pwa-standalone-navigation`. This document stays on the separate planning branch.

## Resumption

In each repository run `git fetch origin` and `git switch --track origin/feature/pwa-standalone-navigation` on a fresh checkout. Inspect `git log --oneline` and the diff from origin/main (COS) or origin/master (Tournament Builder). Implement separate manifests and icons, reciprocal navigation and online status. Validate both Pages layouts together with Chromium and WebKit, run both regression suites and the tournament production build, then release both and verify live. Physical phone installation remains outside automated coverage.
