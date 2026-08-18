# Light verify — design

> **Superseded on 2026-08-13:** light verification now runs an isolated,
> agent-selected runtime directly from the ticket worktree and never merges into
> local main. See `2026-08-13-isolated-worktree-verify-design.md`. The history
> below records the earlier iterations and is not the current contract.

> **Errata (user correction, same day):** light KEEPS the guarded merge into
> local main — the env must serve the change for browser testing to mean
> anything. What light skips is only the `AUTOPILOT_VERIFY_CMD` gate on the
> merged main (full's integration proof). The lock, broadcast, and rollback
> machinery therefore run in both flavors; the "no git ops / test whatever the
> env serves" sections below describe the superseded first iteration.

`--verify` becomes a light, no-git-ops mode by default; the merge pipeline from
`2026-07-27-verify-dirty-merge-lock-design.md` moves behind `--verify=full`.

## Modes

`AUTOPILOT_VERIFY`: `off | light | full`.
- Bare `--verify` → `light` (new default). `--verify=full` → `full`.
- Legacy `on` behaves as `light` (`verify_enabled` accepts it; `verify_full`
  is true only for `full`).

## Light path (no git operations in the source repo)

- Test-plan phases 07a–c run unchanged (plan → codex cross-review → refine).
- **Skipped:** verify lock, `restart_announce`, merge into local main,
  `AUTOPILOT_VERIFY_CMD` on merged main, rollback, env-reload prompt.
  `local_merge_done` is marked with a "skipped (light)" log so resume state
  stays consistent.
- **Kept:** the foreign-restart standby loop, restart-epoch capture, and the
  env health check — the env is shared, so waiting out someone else's restart
  and retrying invalidated steps still matter.
- **Environment attribution:** light tests *whatever the env serves*, so
  autopilot records what that is — `ENV_BRANCH` / `ENV_HEAD` / `ENV_DIRTY`
  captured from the source repo and exported; the browser-verify prompt stamps
  an "Environment under test" header into `test-results.md`. If the env isn't
  serving the ticket branch, that's a logged warning, not a block.

## Browser + API scenarios

- 07a tags every test-plan step `[browser]` or `[api]` — `[api]` with the
  exact request (method, path, headers, body) and expected response.
- 09 drives `[browser]` steps through agent-browser like a real user, and
  executes `[api]` steps as direct HTTP calls (curl against `APP_URL`);
  evidence is request + response excerpt instead of a screenshot.

## Decisions log

- Light is the default; full is opt-in (`--verify=full`).
- Light targets whatever the dev env serves — no reload prompt, attribution
  recorded instead.
- The merge/lock machinery stays merged and maintained for full mode.
