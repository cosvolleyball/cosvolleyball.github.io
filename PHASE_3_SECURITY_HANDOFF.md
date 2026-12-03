# COS Volleyball · Phase 3 security and privacy handoff

## Release state

**Released and verified.** The owner approved [PR #18](https://github.com/cosvolleyball/cosvolleyball.github.io/pull/18) at `b33c5c5`. The production branch `main` now points to [`f8e2ba1`](https://github.com/cosvolleyball/cosvolleyball.github.io/commit/f8e2ba18927ef2eca6316ee123a93bf64ad5b408). Its tree matches the reviewed candidate. [Successful Pages deployment](https://github.com/cosvolleyball/cosvolleyball.github.io/actions/runs/47061558473)

Before the migration, the owner accepted a recovery copy scoped to the function and nine table privileges affected. An isolated PostgreSQL restore reproduced the prior function body and all nine grants. Reapplying the migration there passed the registration privacy checks. The archived SQL contains database definitions and grants only. Its SHA-256 is `f8a1417a1a83cd9a83cf59aeb67f1af7760c88257aec8415013acd7ebabe4392`. A full production data backup remains unverified. [Recovery copy](recovery/phase-3-pre-release/registration-function-and-grants.sql)

Supabase recorded `registration_privacy` as `20261203075152` before the merge. The live six-argument function matched the rehearsed definition. The seven-argument retry function and both execution ACLs matched their preflight state. RLS remained enabled on all three tables. The authenticated role retained event and registration CRUD and organizer membership lookup; the nine additional privileges were absent. The hosted security advisor reported the same four categories and counts as the development review.

The public Pages endpoint served seven checked files byte-for-byte from the approved build, including the local SDK. A fresh anonymous WebKit session loaded the live event feed, organizer sign-in screen, public Teams Manager and Gym Display. Authenticated sign-in, registration submission and email delivery were not exercised against production. Earlier isolated workflow tests are documented below. Phase 2 manual production testing passed before release.

The owner approved the release and scoped recovery copy. COS Auth account creation, registration verification, disciplinary emails, off-site backups and paid password screening remain separate decisions.

| Severity | Finding and disposition |
| --- | --- |
| High impact, limited exposure | The authenticated database role held table-wide TRUNCATE on events, registrations and organizers. PostgreSQL row policies do not constrain this privilege. Ordinary PostgREST CRUD does not expose TRUNCATE. Removed it and unused TRIGGER and REFERENCES grants from those three tables. Member CRUD and self-membership lookup are preserved. |
| Medium | The six-argument signup function included the newly issued management credential in the caller’s receipt. Its recipient could manage that registration without controlling the mailbox. Both signup signatures now return a receipt and the existing email trigger retains the credential. The website already used the seven-argument signature. An external legacy client that relied on the returned credential must use the emailed link. Previously issued links still work. |
| Medium | Logout, account replacement or slow organizer actions could leave old event, finance or roster information visible. The site clears private views and editor/finance forms on identity changes, invalidates pending loads, and suppresses stale event/finance feedback. Teams Manager already guards private snapshots by organizer and session. |
| Medium, owner decision | Email self-signup is enabled with automatic confirmation. Email is the only enabled login provider. This does not establish mailbox ownership or confer organizer membership. Favor disabling public **Auth account creation** if only provisioned organizers need accounts. Anonymous gym registration operates separately. No Auth setting changed. |
| Medium, owner decision | Registration requires an email address but does not verify control. An unauthorized registration can reserve a place, send unwanted mail, or disclose a player-facing restriction or ban reason. Existing duplicate and retry checks bound repeat confirmations for one active registration and event. They do not identify the person submitting a different address. The established reason display was preserved for owner review. |
| Low | Failed-registration retry keys previously retained plaintext email in same-tab session storage. New keys use an event-specific digest. A matching interrupted Phase 2 request migrates on retry, and success removes its key. Other legacy entries expire with the tab. This minimizes casual exposure and does not isolate same-origin JavaScript. |
| Supply-chain exposure | All three browser entry points previously downloaded a privileged runtime SDK from an external CDN. The site now serves the same pinned Supabase SDK 2.119.2 from its own Pages artifact, including for Teams Manager and Gym Display. No CDN compromise was observed. Referrer suppression is set in the initial page head before asset loads. |

## Access, rendering and abuse

COS organizers share site-wide operational access by design. Membership is checked independently of being signed in. Direct client grants are absent on Teams Manager private tables and internal email tables. Public events disclose event details, published fees/payment instructions and capacity. A valid invite is required for private event information and its roster. An emailed management credential selects a single registration. A roster exposes names and registration status. Contact, payment records, skill data, access history and unpublished team drafts stay in organizer workflows. Starting a Teams Manager session intentionally publishes its event title even for a private source event. Published team display names, court activity and player controls are also intentional.

Teams Manager start, winner, sub, rotation and transfer operations validate active state, rotation and eligible participants where applicable. Public actions are audited. The transactional limits are 120 changes per active session and 40 per game per rolling minute. The live database catalog, existing migration and fixture tests support retaining these limits. They prevent bursts, not an incorrect first action by someone with the public link. Gym Display uses an anonymous client with no persisted organizer session and reads public match information. No player account, event code, IP logging or verification requirement was added.

Reviewed HTML-template sinks, escaped user-visible fields, DOM text assignment, and constrained IDs/status values. Existing HTML-escaping, plain-text reason, calendar and sensitive-field regressions passed. No confirmed executable HTML in reviewed user-input paths. Distinct project auth keys prevent accidental interference between sites, but both sites run under the same browser origin. COS and its Teams Manager intentionally share the COS session. Separate hosting is a product/infrastructure decision.

## Artifacts and validation

- Database commit `f8b4cb9`. `db/site/migrations/20261203000001_registration_privacy.sql` replaces the existing six-argument `public.register_for_open_gym` body in place and narrows grants. Its predecessor definition matched the read-only hosted definition. No rows or schemas require conversion. Existing request IDs, email-trigger behavior, invitations, payments and retries are preserved.
- Browser and SDK commit `f0abce6`. The website entry points, Pages packaging, staging server and browser fixtures use the local SDK. `scripts/vendor-supabase/` contains its exact build inputs, integrity lockfile and builder. Clean `npm ci --ignore-scripts` followed by `npm run build` reproduced the shipped SDK and license file byte for byte. SDK SHA-256 `0058128072ee9de436236429bfaa5354b4cb68cb9b6739ce197cad0dd9178a0b`.
- Projection checks at `b33c5c5`. The PostgreSQL 17 fixture passed both receipt signatures and same-request retry, retained database-side management tokens, the authenticated grant matrix, private event and registration projection tests, the Teams Manager role matrix (33 functions and 11 protected tables), and public burst-limit rollback/recovery. A custom-format dump of the synthetic site restored into a new database and the receipt/grant checks passed again. Real mail was not sent.
- COS frontend suites passed 50 site regressions and 56 additional tests. Pages packaging passed. WebKit covered retry of a pre-upgrade interrupted registration, removal of plaintext email from its storage key, roster/logout, public match/sub/transfer, read-only Gym Display and same-origin sign-in to both projects simultaneously. Signing out of Tournament Builder left the verified COS session intact across reload.
- npm audit found zero known findings for the locked site test, browser test and SDK builder packages. Gitleaks scanned locally available Git history with redacted output. Five matches were intentionally public browser keys and one was documentation text. No privileged credential confirmed in scanned history. GitHub secret values were not inspected. Actions testing uses read-only contents permissions. Pages deployment also has Pages/OIDC write permissions in the deployment workflow. Tests/build and deployment share that job, and third-party action tags are mutable. Splitting the job or pinning audited revisions is an optional workflow follow-up.
- The Free organization tier and disabled leaked-password protection were confirmed. Exact private Auth session lifetime, refresh-token policy, password settings and an existing owner-managed production backup were not independently evidenced. No production Auth settings were exercised or real accounts created. The external email worker was outside these two repositories.

## Pre-release decisions and recovery procedure

1. Approve or defer the code/migration release independently of the following product decisions. Decide whether to close COS Auth self-signup, move individual disciplinary reasons to the mailbox, or introduce a short-lived email confirmation before reserving a place. Confirmation would add a registration step and needs rules for pending spots, expiry, resends, lost email and organizer check-ins. A lighter option is to retain immediate booking and notify recipients with the management link, as today. Event-specific codes for public game-day changes would add player friction. No event code is proposed for this release.
2. Confirm the owner, destination, retention and most recent successful restore for encrypted off-site backups; keep credentials, payment/contact data and dumps outside Git. Supabase recommends regular off-site exports on Free. Its leaked-password screening requires Pro or higher. Select a plan or explicitly accept that feature gap. No paid change, backup automation or production export was initiated. [Backup guidance](https://supabase.com/docs/guides/platform/backups) · [Password security](https://supabase.com/docs/guides/auth/password-security)
3. After explicit release approval, confirm current production and candidate SHAs, green checks, baseline grants/function definition and a recoverable backup. Apply only the COS migration in one transaction. Verify the migration receipt, unchanged function signatures/EXECUTE and organizer CRUD, removed table-wide privileges, and the revised receipt definition through metadata. Merge PR #18 and verify the Pages run, versioned local SDK, public event view and organizer login. Production email and any write-based smoke test require a designated owner test event and mailbox.
4. A migration failure rolls back atomically. If the frontend regresses, restore the prior Pages revision; the SQL remains compatible with the previous website. Prefer a corrected function or a narrowly justified privilege adjustment over restoring the disclosed bearer credential or blanket grants. Preserve live registrations and payments. A database restore requires separate owner coordination and reconciliation of writes since the backup. Update the Master Project Record as deployed only after production verification.

## Hosted security advisor dispositions

Each row records one returned advisory instance. The same function can appear once for each execution role. Additional invoker wrappers and grants were reviewed in the catalog.

| Level | Role or object | Finding | Disposition |
| --- | --- | --- | --- |
| INFO | RLS | `public.tm_action_audit` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_game_appearances` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_game_subs` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_games` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_memberships` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_profiles` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_rotations` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_session_players` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_sessions` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_teams` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `public.tm_transfers` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `volleyball_internal.email_dispatch_config` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| INFO | RLS | `volleyball_internal.email_outbox` | Intentional default-deny. Private records are accessed through authorized routines; no client table grant. |
| WARN | anon | `public.cancel_my_open_gym_registration(p_manage_token uuid)` | Checks the registration management credential before cancellation. |
| WARN | anon | `public.event_player_roster(p_event_id uuid, p_invite_token uuid)` | Published event, valid private invitation when applicable, names and status only. |
| WARN | anon | `public.my_open_gym_registration(p_manage_token uuid)` | Exact management credential, limited receipt fields. |
| WARN | anon | `public.private_open_gym_event(p_invite_token uuid)` | Requires a matching invite and published private event. |
| WARN | anon | `public.public_open_gym_events()` | Ongoing or upcoming published public events only, with event-level display fields. |
| WARN | anon | `public.register_for_open_gym(p_event_id uuid, p_name text, p_email text, p_phone text, p_payment_method text, p_invite_token uuid)` | Public registration with validation, duplicate/capacity checks and private invitation check. Phase 3 narrows the legacy receipt. |
| WARN | anon | `public.register_for_open_gym(p_event_id uuid, p_name text, p_email text, p_phone text, p_payment_method text, p_invite_token uuid, p_request_id uuid)` | Public registration with validation, duplicate/capacity checks and private invitation check. Phase 3 narrows the legacy receipt. |
| WARN | anon | `public.tm_public_cancel_sub(p_game_id uuid, p_session_player_id uuid)` | Public substitution cancellation scoped to the current game, with eligibility and audit. |
| WARN | anon | `public.tm_public_game_subs(p_game_id uuid)` | Public game substitution display with game-state scoping. |
| WARN | anon | `public.tm_public_record_sub(p_game_id uuid, p_session_player_id uuid, p_target_team_id uuid)` | Public game-day substitution with eligibility checks and audit. |
| WARN | anon | `public.tm_public_report_winner(p_game_id uuid, p_winner_team_id uuid)` | Eligible active game, valid participating team, first-valid outcome and audit. |
| WARN | anon | `public.tm_public_snapshot()` | Active public game-day projection and published rosters. |
| WARN | anon | `public.tm_public_start_game(p_game_id uuid)` | Checks the current rotation and ready game before starting it, with audit. |
| WARN | anon | `public.tm_public_transfer(p_rotation_id uuid, p_session_player_id uuid, p_to_team_id uuid)` | Checks eligible teams and player under the active rotation, with audit. |
| WARN | anon | `public.tm_public_transfer_options(p_rotation_id uuid)` | Eligible transfer choices for published game-day use. |
| WARN | authenticated | `public.cancel_my_open_gym_registration(p_manage_token uuid)` | Checks the registration management credential before cancellation. |
| WARN | authenticated | `public.event_player_roster(p_event_id uuid, p_invite_token uuid)` | Published event, valid private invitation when applicable, names and status only. |
| WARN | authenticated | `public.finance_void_transaction(p_transaction_id uuid, p_reason text)` | Organizer membership, valid recorded transaction and reason. Existing ledger history is retained. |
| WARN | authenticated | `public.my_open_gym_registration(p_manage_token uuid)` | Exact management credential, limited receipt fields. |
| WARN | authenticated | `public.private_open_gym_event(p_invite_token uuid)` | Requires a matching invite and published private event. |
| WARN | authenticated | `public.public_open_gym_events()` | Ongoing or upcoming published public events only, with event-level display fields. |
| WARN | authenticated | `public.register_for_open_gym(p_event_id uuid, p_name text, p_email text, p_phone text, p_payment_method text, p_invite_token uuid)` | Public registration with validation, duplicate/capacity checks and private invitation check. Phase 3 narrows the legacy receipt. |
| WARN | authenticated | `public.register_for_open_gym(p_event_id uuid, p_name text, p_email text, p_phone text, p_payment_method text, p_invite_token uuid, p_request_id uuid)` | Public registration with validation, duplicate/capacity checks and private invitation check. Phase 3 narrows the legacy receipt. |
| WARN | authenticated | `public.tm_org_add_walkin(p_session_id uuid, p_name text, p_email text)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_adjust_roster(p_rotation_id uuid, p_in_player_id uuid, p_team_id uuid, p_out_player_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_correct_appearance(p_game_id uuid, p_wrong_player_id uuid, p_correct_player_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_correct_transfer(p_rotation_id uuid, p_session_player_id uuid, p_to_team_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_correct_winner(p_game_id uuid, p_winner_team_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_draft(p_session_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_end_rotation(p_rotation_id uuid, p_early boolean)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_end_session(p_session_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_game_appearances(p_game_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_publish_draft(p_session_id uuid, p_expected_revision bigint)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_roster(p_session_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_save_draft(p_session_id uuid, p_expected_revision bigint, p_teams jsonb)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_save_profile(p_email text, p_name text, p_skill smallint, p_gender text, p_positions text[])` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_set_attendance(p_session_player_id uuid, p_attendance text)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_start_session(p_event_id uuid, p_format smallint, p_balance_skill boolean, p_balance_gender boolean, p_balance_positions boolean)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_stats(p_session_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_teammate_pairs(p_session_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_org_transfers(p_rotation_id uuid)` | Organizer membership required for this game-day operation. Preserve authenticated execution. |
| WARN | authenticated | `public.tm_public_cancel_sub(p_game_id uuid, p_session_player_id uuid)` | Public substitution cancellation scoped to the current game, with eligibility and audit. |
| WARN | authenticated | `public.tm_public_game_subs(p_game_id uuid)` | Public game substitution display with game-state scoping. |
| WARN | authenticated | `public.tm_public_record_sub(p_game_id uuid, p_session_player_id uuid, p_target_team_id uuid)` | Public game-day substitution with eligibility checks and audit. |
| WARN | authenticated | `public.tm_public_report_winner(p_game_id uuid, p_winner_team_id uuid)` | Eligible active game, valid participating team, first-valid outcome and audit. |
| WARN | authenticated | `public.tm_public_snapshot()` | Active public game-day projection and published rosters. |
| WARN | authenticated | `public.tm_public_start_game(p_game_id uuid)` | Checks the current rotation and ready game before starting it, with audit. |
| WARN | authenticated | `public.tm_public_transfer(p_rotation_id uuid, p_session_player_id uuid, p_to_team_id uuid)` | Checks eligible teams and player under the active rotation, with audit. |
| WARN | authenticated | `public.tm_public_transfer_options(p_rotation_id uuid)` | Eligible transfer choices for published game-day use. |
| WARN | authenticated | `public.volleyball_organizer_set_access(p_email text, p_action text, p_reason text)` | Organizer membership required to change an access rule. |
| WARN | Auth | Leaked-password protection | Disabled, Free plan. Paid enablement requires owner approval. |
