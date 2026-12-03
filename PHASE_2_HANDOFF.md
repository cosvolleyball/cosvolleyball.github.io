# COS Volleyball database integrity handoff

Development branch `fix/phase-2-database-integrity` starts at `5ad8ff8`. Phase 1 is deployed. The Phase 2 website and database release is pending.

## Changes and evidence

The six-argument registration RPC already locks the event and queues eligible waitlisted players first. The seven-argument overload serializes receipt lookup and persists a browser-generated request ID in the original booking transaction. A partial unique index protects normalized active emails. The organizer cancellation RPC uses the event-before-registration order of public cancellation. Session creation now reads and locks the published event before checking visibility and importing both roster tables.

The event editor permits price changes. Marked-paid totals previously multiplied the current event price by the number paid. New payments capture the event fee when marked paid. Existing paid rows use the amount previously displayed. At inspection, no paid event had an audited price edit and 22 paid rows lacked a payment timestamp. Pre-audit receipts cannot be independently reconstructed.

The isolated registration, cancellation and payment checks, 49 DOM checks, 56 Node tests, Pages preparation and the WebKit lost-response/reload fixture passed. Remaining release checks include the combined legacy-data migration rehearsal and a queued roster-import test.

## Release and recovery

Apply `db/site/migrations/20261202215444_registration_integrity.sql` and `db/release/migrations/20261202220601_atomic_session_roster.sql` transactionally before deploying the new client. Verify the overloads, index, trigger, paid snapshots and session lock from the live catalog. Then merge to main, verify the Pages workflow and check the public document revision. Both migrations support the previous website. If Pages fails, retry or redeploy the Phase 1 frontend while retaining the new columns, receipts and amounts. An enrollment conflict or historical-price preflight failure aborts the migration. Resolve the underlying records with the organizer before retrying. Never delete enrollment or payment rows to clear a migration error.

Run `db/tests/registration_integrity.py` only against a disposable local database. Teams Manager concurrency contracts use their staged schema and `team_game_participation.sql` covers the currently released roster-at-start rule. Email delivery, physical Gym Display hardware and broader access hardening remain outside this phase.
