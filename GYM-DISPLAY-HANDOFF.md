# Gym Display release

Development branch `feature/gym-display` starts at main `9bf6ddd`. The public snapshot contains rotation UUID, status, format, team memberships and the authoritative two-court game schedule. The public game substitutes RPC identifies temporary players for a game. No database updates are needed. Neither an ordinal rotation number nor a historical completed session is part of the public contract.

Resume with `git fetch origin && git switch --track origin/feature/gym-display` in a fresh checkout. Compare against origin/main, finish the display, run both regression and layout suites, capture four/five/six team screenshots, then review PR checks. Release only once all checks pass. Verify Pages and the read-only live page. This handoff stays on this separate docs branch.
