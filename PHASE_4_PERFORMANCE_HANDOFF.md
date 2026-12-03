# COS Volleyball · Phase 4 performance and usability

## Release state

**Released and verified.** The owner approved [PR #19](https://github.com/cosvolleyball/cosvolleyball.github.io/pull/19). Production `main` is at [`7e9ab1e`](https://github.com/cosvolleyball/cosvolleyball.github.io/commit/7e9ab1ee93b925b896f26b7eb2c048613506aa7b), whose tree matches the reviewed `perf/phase-4` candidate `55666b6`. [Successful Pages deployment](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/47184382488)

Supabase recorded `gym_display_rotation_number` as `20261203192234` before merge. The live function body matched the reviewed migration. Owner, execution grants and security settings matched the pre-release definition. The [recovery copy](recovery/phase-4-pre-release/tm_public_snapshot.sql) records the previous definition and grants.

Ten served assets matched the release build. A read-only WebKit check in the Asia/Tokyo time zone verified that the public event feed still shows Mountain Time, and loaded the organizer sign-in screen, Teams Manager and Gym Display. There was no active rotation in production during verification. Numbering and the connected/fallback timing were verified in isolated tests. Physical TV testing remains open.

| Checkpoint | Change |
| --- | --- |
| `2601796` | Use Colorado Springs event time and page organizer lists. |
| `2386796` | Display published rotation numbers and lower connected Gym Display polling. |
| `aab27da` | Restore public reads on reconnect and page the Teams Manager event picker. |
| `55666b6` | Wait on the registration dialog in regressions instead of a fixed timer. |

## Confirmed issues and changes

- Listings, registration and management dates, finance event labels and the session picker used the browser time zone. `website/app.js`, `website/index.html` and `website/teams/teams.mjs` now use `America/Denver`. A July fixture starting at 01:00 UTC on Thursday displays Wednesday at 7:00 PM MDT. The editor rejects spring-forward gaps, preserves the saved occurrence when editing a repeated fall-back hour, and uses the first occurrence for a newly entered ambiguous time. Duration stays elapsed minutes, and calendar export still carries exact UTC instants.
- The finance event picker stopped at 500, and organizer lists and private listing counts could hit the API cap. The shared reader in `website/connection.mjs` uses 500-row ranges and deterministic ordering. The affected organizer lists, picker options and private counts now page. The finance fixture includes all 1,001 events plus the unlinked option. Private counts exclude cancelled registrations at the query and accumulate once per row instead of filtering the full registration list per event. Audit timelines keep their labeled recent-history limits.
- Gym Display exposed a shortened rotation UUID. `db/release/migrations/20261203100000_gym_display_rotation_number.sql` adds `rotation_number` to the existing `public.tm_public_snapshot()` projection. It returns the sequence of the latest public rotation and skips draft rotations. The board renders the number when available. A frontend pointed at the prior projection still shows format and round. The JSON type, session and player fields, function ACL, and public-write workflows are preserved.
- `website/teams/public-feed.mjs` and the display controller use a watchdog every 30 seconds when realtime is subscribed, compared with eight seconds before. The browser clock fixture verified the new interval and eight-second recovery after channel failure. This reduces timer-driven idle reads from approximately 7.5 to 2 per minute, about 73%. Broadcast changes and online recovery still trigger immediate refresh paths. If a broadcast is missed while the channel appears connected, the watchdog may take up to its 30-second interval to find the change. Teams Manager retains eight-second polling.
- The public COS pages retry their read when the browser comes back online. Registration remains explicitly submitted by the player. Existing revisioned Pages asset URLs and network-only database reads remain in use. No service worker was introduced.

## Index and workload review

Read-only hosted advisors returned 29 foreign-key index candidates, five RLS evaluation hints and five unused-index notices. The sampled catalog showed existing leading indexes for registration event/status, rotation session/sequence, game rotation/round/court, and membership team. This covered the changed read paths at observed scale. The sample estimated 5 events, 131 registrations and 30 games. The findings for child-table cleanup, unused indexes and RLS evaluation did not demonstrate a release-relevant bottleneck. No index or RLS policy was changed. See [Supabase advisor guidance](https://supabase.com/docs/guides/observability/advisors).

COS public upcoming-event and public roster RPCs still use a single response. Existing volumes gave no evidence of these public routes nearing the API cap. Historical organizer views now traverse all pages and may need an explicit paging UI as history grows. Physical TV and installed-device behavior need hardware validation. No production load test was run. Phase 3 Auth, email and backup decisions and public team registration stay outside this release.

## Validation

- 52 site regressions and 56 additional tests passed. The 52 site regressions also passed from Tokyo and Los Angeles clock settings in addition to Denver, including DST and late-day rollover.
- Prepared Pages artifact and targeted WebKit checks passed. Tests exercised registration retry, reconnect, check-in, mobile finance layout, Teams Manager game controls and logout, plus Gym Display at 1080p.
- Isolated PostgreSQL tests passed for migration on the Phase 3 schema, unchanged grants, exact public projection, draft exclusion, and fresh Team Manager migration installation with source rows unchanged. See `db/tests/gym_display_rotation_number.sql`.

- All four COS PR workflows passed, including [Teams Manager local Supabase integration](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/47183125282).

## Release procedure and recovery

After explicit approval, verify the reviewed candidate SHA and unchanged production baseline. Capture the current `tm_public_snapshot()` definition and grants in the release record. Apply the single additive migration transactionally to COS. Verify recorded migration, function ACL and the public field when a designated test rotation is available. Then merge PR #19 to `main`, confirm the Pages workflow and verify the live public event and Gym Display routes. A former client ignores the added JSON key, so the earlier Pages revision can be redeployed independently. The former function can also be restored from the captured definition without modifying data. The migration has no table backfill. Record actual deployed SHAs and evidence in the Master Project Record after verification.
