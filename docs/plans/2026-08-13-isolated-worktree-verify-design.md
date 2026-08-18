# Isolated worktree verification — design

**Goal:** Make small UI and server changes cheap to exercise without booting a
project's normal Docker stack or merging verification code into local main.

## Modes

- Bare `--verify` (`light`) is worktree-owned and never performs git integration.
- `--verify=full` preserves the guarded local-main merge, verify command, attached
  environment health check, restart broadcast, and rollback path.
- The final delivery action is unchanged; verification itself never pushes.

## Agent-selected runtime

The light test-plan pass classifies the smallest topology that proves the diff:
`command-only`, `client-only`, `server-only`, `client+server`, or `full-stack`.
It records supported commands, working directories, health probes, dynamic port
placeholders, and any client-to-server configuration. To keep small fixes fast,
light stops after that focused pass; full adds cross-review (which explicitly
challenges unnecessary services and Docker use) and refinement.

In light mode the verifier re-checks that decision, launches from the ticket
worktree on unused loopback ports, executes `[browser]`, `[api]`, and `[command]`
steps, and tears down only processes/containers it created. It never uses a shared
environment as evidence and never checks out, merges, commits, or pushes.

The browser binary is no longer a shell-level gate: the phase agent may have a
browser skill or MCP, and command/API-only plans do not need browser tooling. Any
missing capability or startup failure is written to test results as failed evidence.

## Compatibility

The `local_merge_done` marker and `08-local-merge` verb remain in the state ladder.
They are a no-op marker in light mode so existing runs and managed-mode phase names
stay resumable. Full mode retains the existing top-level-shell lock/trap choreography.

## Managed supervision

Managed mode keeps runtime judgment at the top as well as execution inside the phase.
The read-only `autopilot runtime-context` verb resolves the actual review diff and
returns scripts from the root, nearest changed packages, and plausible sibling
client/server runtimes. It never executes a package script.

Before visual verification, test-plan authoring, and runtime execution, the master
uses that briefing plus focused manifest/config inspection to form the minimum-runtime
hypothesis. It then allocates ports and launches the discovered project commands via
`runtime-start`, which records PID start identity, logs, cwd, and URL in the worktree.
Child phases attach to this managed runtime. The master calls `runtime-stop` after the
last consumer, and the outer launcher repeats cleanup on EXIT as an interruption
backstop. Thus semantic and process ownership both stay at the top while safe detach/
cleanup mechanics remain deterministic. No project-specific Autopilot configuration
is required.
