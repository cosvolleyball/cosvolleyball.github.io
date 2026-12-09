# Open Gym release handoff

[Master Design Record](https://chatgpt.com/space/page_512a073ce4f481918166881fdd7c10f1)

The COS main site links to Pickup. The feature is at `/pickup/`, with organizer controls at `/pickup/organizer/` and the read-only Gym Display at `/pickup/display/`. This queue is independent of event registration and Teams Manager.

## Database and rollout

- `migrations/20261207000001_open_gym.sql` is a single additive transaction. It creates a private schema with RLS enabled, three explicitly granted RPCs, and feature-specific tables and indexes. It uses the existing `public.organizers` membership, pgcrypto functions in the `extensions` schema and Supabase Realtime broadcast. It does not require an Auth setting, exposed schema, extension installation or legacy data backfill on the current COS database.
- Each queue or profile operation takes the same lock before checking authorization, capacity, membership and session state. End, Next, Skip, Previous and destructive team edits check the reviewed queue revision. Leave, Transfer and substitute withdrawal check the exact signup. Profile edits, PIN resets and availability changes check the reviewed profile version. Deactivation also checks the reviewed session and queue revision.
- Queue request receipts are deleted with the session. Start and profile operations use UUIDv7 request IDs and keyed digests that expire after 24 hours. They survive session cleanup and request rejection without keeping personal details or attendance history. Clients send the same action and ID when the outcome is uncertain. Tabs open during rollout must reload to use the new guard fields.
- Personal and shared PINs use cost-10 bcrypt with individual salts and a random server-held pepper. Login is required for organizer functions. Browser ownership uses a separate random 256-bit token whose SHA-256 digest is the only stored copy on the server. Public broadcasts contain only an invalidation event. Public views refresh on reconnect and fall back to polling.
- Incorrect PIN attempts are capped at eight per target or browser and 100 across the feature per ten-minute window. Total verification work is also limited. Profile requests and public queue mutations have separate caps. An organizer can do queue work without the shared PIN and reset credentials when needed.
- Before an approved release, confirm the branch, review the isolated results and verify that the production branch still matches the tested baseline. Run `preflight.sql` read-only on production. Capture a recoverable baseline for affected object definitions and existing grants if the production configuration has changed. No migration or deployment is authorized by this handoff.
- Once the owner separately approves release, apply the migration transaction and verify the three RPC grants, private schema access, RLS and the expected no-active-session response. Verify an unauthorized authenticated account cannot enter organizer controls. Merge the tested branch as the final release step to trigger the existing GitHub Pages build. Verify the deployed revision, navigation, public page and display, plus an organizer checkpoint. Coordinate the first live session and any write smoke tests with the owner. Keep the agreed initial PIN or have the organizer set a different one before real play if they want it restricted.
- If the migration errors, the transaction rolls back. Stop the release and inspect before retrying. If the feature has to be withdrawn after installation, run `suspend_access.sql` and revert the feature's frontend release through GitHub Pages. Suspend/revert leaves player records and any live state intact. Verify the prior site, then use `restore_access.sql` only after checking the repaired version and organizer access. Avoid dropping the schema as a recovery step because it may contain player profiles. Preserve any needed dumps within approved restricted storage.

## Reproduce validation

Use a disposable PostgreSQL 17 Supabase-compatible fixture with pgcrypto installed in the `extensions` schema, the COS organizer table plus Auth claims and the Realtime send shim. The existing `db/tests/fixture.sql` provides the minimal Auth and broadcast fixture. A local COS baseline clone may also be used. Never point the following commands at a hosted production connection.

    psql -v ON_ERROR_STOP=1 -f db/pickup/preflight.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/migrations/20261207000001_open_gym.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/migrations/20261208000436_open_gym_optional_last_name.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/migrations/20261208060000_open_gym_post_audit.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/migrations/20261208063000_open_gym_server_time.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/migrations/20261208192610_open_gym_player_privacy.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/migrations/20261209052847_open_gym_refresh_signup_labels.sql
    psql -v ON_ERROR_STOP=1 -f db/pickup/tests/queue.sql
    PICKUP_TEST_DATABASE=pickup_dev python3 db/pickup/tests/concurrency.py
    npm ci --prefix tests
    npm test --prefix tests
    python3 scripts/prepare_pages.py /tmp/pickup-pages "$(git rev-parse HEAD)"
    npm ci --prefix tests/browser
    npx --prefix tests/browser playwright install webkit
    PICKUP_TEST_DATABASE=pickup_dev PICKUP_TEST_SITE=/tmp/pickup-pages node tests/browser/pickup.mjs

The browser suite uses a loopback-only adapter, synthetic profiles and the actual PostgreSQL RPCs. The adapter emulates Supabase Auth and broadcast transport so no hosted project is required. Set `PICKUP_CHROMIUM_PATH` to run the same workflows with a local Chromium executable.

## Owner testing checklist

Run these checks on an isolated staging site before approving release. Avoid real player details and production PINs.

1. On iPhone in Brave, tap **Pickup** from COS and confirm the page says **Open Gym**. Register a test profile with a PIN starting with zero. Confirm the numeric keypad opens and check that the profile only appears after organizer approval.
2. Select several players and intentionally use a later team. Verify all names arrive together, earlier placeholders remain selectable, and the queue keeps four empty teams at the tail.
3. In another browser, transfer one of those players with their personal PIN. Confirm the first browser loses only that player's controls. Try a substitute signup and withdrawal. Check the display updates when Up Next changes.
4. Call a full team using the shared PIN and try **Previous Team**. Confirm the roster and cooldown return. Skip an incomplete front team with another team waiting, and verify that only the organizer or forming browser can skip it.
5. Pause and resume the queue. Close registrations and check that an occupied-team transfer still works. End the test session after closing, then confirm the pending profile list and directory remain.
6. On the gym screen, confirm the four occupied teams fit at 1080p. Disconnect briefly, change the queue on another device, and reconnect. Verify the display catches up.

## Known limits

Account-free signup allows someone to select another approved player. The default shared PIN is deliberately known until changed. The one-successful-call cooldown can stall the queue when too few eligible players are available. No timed release or override is included in the approved design. Native keypad behavior on the owner's iPhone and real Supabase Auth/Realtime on an isolated hosted project remain owner or staging verification items.
