#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/config.sh"
  source "$LIB_DIR/verify.sh"
  TMP="$(mktemp -d)"
}

teardown() {
  managed_runtime_stop_all "$TMP/wt" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}

@test "env_healthy false when AUTOPILOT_HEALTHCHECK unset" {
  unset AUTOPILOT_HEALTHCHECK || true
  run env_healthy
  [ "$status" -ne 0 ]
}

@test "env_healthy runs the command: 0 on success, non-0 on failure" {
  AUTOPILOT_HEALTHCHECK="true" run env_healthy
  [ "$status" -eq 0 ]
  AUTOPILOT_HEALTHCHECK="false" run env_healthy
  [ "$status" -ne 0 ]
}

@test "managed_runtime_free_port returns an available numeric loopback port" {
  run managed_runtime_free_port
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]+$ ]]
  [ "$output" -gt 0 ]
  [ "$output" -lt 65536 ]
}

@test "managed runtime starts, records identity, and stops its process tree" {
  wt="$TMP/wt"
  mkdir -p "$wt/.autopilot"
  run managed_runtime_start "$wt" sleeper . "" "sleep 60"
  [ "$status" -eq 0 ]
  pid=$(echo "$output" | jq -r .pid)
  token=$(echo "$output" | jq -r .start_token)
  kill -0 "$pid"
  _managed_runtime_identity_matches "$pid" "$token"
  file=$(managed_runtime_file "$wt")
  [ "$(jq -r .status "$file")" = "running" ]
  [ "$(jq -r '.services[0].name' "$file")" = "sleeper" ]
  managed_runtime_stop_all "$wt"
  ! kill -0 "$pid" 2>/dev/null
  [ "$(jq -r .status "$file")" = "stopped" ]
  [ "$(jq -r '.services[0].status' "$file")" = "stopped" ]
}

@test "managed runtime cleanup ignores a stale/reused pid identity" {
  wt="$TMP/wt"
  mkdir -p "$wt/.autopilot/runtime"
  file=$(managed_runtime_file "$wt")
  jq -n --argjson pid "$$" \
    '{owner:"managed-master",status:"running",services:[{name:"stale",pid:$pid,start_token:"definitely-not-this-process",status:"running"}]}' \
    > "$file"
  managed_runtime_stop_all "$wt"
  kill -0 "$$"                       # cleanup did not signal this bats process
  [ "$(jq -r .status "$file")" = "stopped" ]
}

@test "verify_reset_local_main preserves non-overlapping WIP (reset --keep path)" {
  r=$(make_src_repo)
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge -q --no-ff feat -m m
  printf 'wip\n' > "$r/wip.txt"                # untracked WIP
  printf 'keep\nwip\n' > "$r/other.txt"        # tracked WIP, untouched by merge
  verify_reset_local_main "$r" "$backup"
  [ "$(git -C "$r" rev-parse main)" = "$backup" ]
  [ "$(cat "$r/wip.txt")" = "wip" ]
  grep -q wip "$r/other.txt"
}

@test "verify_reset_local_main preserves WIP on merge-touched file (stash fallback)" {
  r=$(make_src_repo)
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge -q --no-ff feat -m m
  printf 'base\nfeat change\nwip line\n' > "$r/file.txt"   # WIP on file the reset touches
  verify_reset_local_main "$r" "$backup"
  [ "$(git -C "$r" rev-parse main)" = "$backup" ]
  grep -q "wip line" "$r/file.txt"             # WIP survived (stash pop may leave conflict markers; line must exist)
}

@test "verify_reset_local_main does not pop a pre-existing stash" {
  r=$(make_src_repo)
  printf 'stashed\n' >> "$r/other.txt"
  git -C "$r" stash push -q -m preexisting
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge -q --no-ff feat -m m
  verify_reset_local_main "$r" "$backup"       # clean tree: nothing to stash, must not pop
  [ "$(git -C "$r" stash list | wc -l | tr -d ' ')" = "1" ]
}

@test "verify_reset_local_main refuses reset --hard when merge --abort fails" {
  r=$(make_src_repo)
  git -C "$r" checkout -q feat
  printf 'keep\nfeat side\n' > "$r/other.txt"  # feat also changes other.txt
  git -C "$r" commit -q -am "feat other"
  git -C "$r" checkout -q main
  printf 'base\nmain change\n' > "$r/file.txt" # conflicting main-side change
  git -C "$r" commit -q -am "main side"
  backup=$(git -C "$r" rev-parse main)
  git -C "$r" merge --no-ff feat -m m >/dev/null 2>&1 || true   # conflicts on file.txt; other.txt auto-resolved
  printf 'keep\nfeat side\npost-merge wip\n' > "$r/other.txt"   # WIP on an auto-resolved file: abort will fail
  run verify_reset_local_main "$r" "$backup"
  [ "$status" -ne 0 ]                          # must report failure, not pretend success
  grep -q "post-merge wip" "$r/other.txt"      # tracked edit survives (no reset --hard)
}

@test "verify_reset_local_main returns non-zero when the final reset fails" {
  r=$(make_src_repo)
  git -C "$r" merge -q --no-ff feat -m m
  run verify_reset_local_main "$r" deadbeef    # bogus backup SHA: every reset fails
  [ "$status" -ne 0 ]
}

@test "verify_merge_to_local_main merges over non-overlapping WIP" {
  r=$(make_src_repo)
  printf 'wip\n' > "$r/wip.txt"
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 0 ]
  grep -q "feat change" "$r/file.txt"          # merged
  [ "$(cat "$r/wip.txt")" = "wip" ]            # WIP intact
}

@test "verify_merge_to_local_main returns 1 and changes nothing when WIP overlaps" {
  r=$(make_src_repo)
  git -C "$r" checkout -q -b work              # start off-main: refusal must put us back here
  printf 'base\nlocal wip\n' > "$r/file.txt"   # WIP on the file feat changes
  before=$(git -C "$r" rev-parse main)
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 1 ]
  [ "$(git -C "$r" rev-parse main)" = "$before" ]
  grep -q "local wip" "$r/file.txt"            # WIP untouched
  [ ! -e "$r/.git/MERGE_HEAD" ]                # not left mid-merge
  run git -C "$r" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]                          # same contract, worktree-safe form
  [ "$(git -C "$r" symbolic-ref --short HEAD)" = "work" ]   # original branch restored
}

@test "verify_merge_to_local_main still returns 2 on real conflicts (clean tree)" {
  r=$(make_src_repo)
  printf 'base\nmain change\n' > "$r/file.txt"
  git -C "$r" commit -q -am "main side"
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 2 ]
  [ -e "$r/.git/MERGE_HEAD" ]                  # left mid-merge for the resolver
}

@test "verify_merge_to_local_main refuses a repo that is already mid-merge" {
  r=$(make_src_repo)
  printf 'base\nmain change\n' > "$r/file.txt"
  git -C "$r" commit -q -am "main side"
  git -C "$r" merge --no-ff feat -m m >/dev/null 2>&1 || true   # leave main mid-conflict
  git -C "$r" rev-parse -q --verify MERGE_HEAD >/dev/null       # sanity: fixture is mid-merge
  run verify_merge_to_local_main "$r" feat
  [ "$status" -eq 1 ]
  git -C "$r" rev-parse -q --verify MERGE_HEAD >/dev/null       # MERGE_HEAD untouched
  [[ "$output" == *"mid-merge"* ]]
}

@test "verify_lock_acquire takes a free lock and records owner pid" {
  r=$(make_src_repo)
  verify_lock_acquire "$r" TICK-1
  [ -d "$r/.git/autopilot-verify.lock" ]
  [ "$(sed -n 1p "$r/.git/autopilot-verify.lock/owner")" = "$$" ]
}

@test "verify_lock_acquire is re-entrant for the same pid" {
  r=$(make_src_repo)
  verify_lock_acquire "$r" TICK-1
  run verify_lock_acquire "$r" TICK-1
  [ "$status" -eq 0 ]
}

@test "verify_lock_acquire reclaims a stale lock (dead owner pid)" {
  r=$(make_src_repo)
  mkdir "$r/.git/autopilot-verify.lock"
  ( sleep 0.01 ) & deadpid=$!
  wait "$deadpid"
  printf '%s\nOTHER-TICKET\n' "$deadpid" > "$r/.git/autopilot-verify.lock/owner"
  AUTOPILOT_LOCK_POLL=1 run verify_lock_acquire "$r" TICK-2
  [ "$status" -eq 0 ]
  [ "$(sed -n 2p "$r/.git/autopilot-verify.lock/owner")" = "TICK-2" ]
}

@test "verify_lock_acquire stands by until a live holder releases" {
  r=$(make_src_repo)
  sleep 30 & holder=$!
  mkdir "$r/.git/autopilot-verify.lock"
  printf '%s\nHOLDER\n' "$holder" > "$r/.git/autopilot-verify.lock/owner"
  ( sleep 2; rm -rf "$r/.git/autopilot-verify.lock" ) &
  start=$SECONDS
  AUTOPILOT_LOCK_POLL=1 verify_lock_acquire "$r" TICK-3
  waited=$((SECONDS - start))
  kill "$holder" 2>/dev/null || true
  [ "$waited" -ge 1 ]                            # actually stood by
  [ "$(sed -n 2p "$r/.git/autopilot-verify.lock/owner")" = "TICK-3" ]
}

@test "_verify_lock_dir resolves the common git dir from a linked worktree" {
  r=$(make_src_repo)
  git -C "$r" worktree add -q "$TMP/wt" feat
  main_lock=$(_verify_lock_dir "$r")
  wt_lock=$(_verify_lock_dir "$TMP/wt")
  # macOS mktemp paths differ as /var vs /private/var — compare physical paths
  [ "$(cd "${main_lock%/*}" && pwd -P)/${main_lock##*/}" = "$(cd "${wt_lock%/*}" && pwd -P)/${wt_lock##*/}" ]
  [ "$(cd "${main_lock%/*}" && pwd -P)" = "$(cd "$r/.git" && pwd -P)" ]
}

@test "verify_lock_acquire survives set -euo pipefail while contending" {
  r=$(make_src_repo)
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/verify.sh'
    mkdir '$r/.git/autopilot-verify.lock'
    ( sleep 1 && rm -rf '$r/.git/autopilot-verify.lock' ) &
    AUTOPILOT_LOCK_POLL=1 verify_lock_acquire '$r' TICK-E
    verify_lock_release '$r'"
  [ "$status" -eq 0 ]
  [ ! -d "$r/.git/autopilot-verify.lock" ]
}

@test "verify_lock_acquire waits on an ownerless lock instead of reclaiming it" {
  r=$(make_src_repo)
  mkdir "$r/.git/autopilot-verify.lock"
  ( sleep 2; rm -rf "$r/.git/autopilot-verify.lock" ) &
  start=$SECONDS
  AUTOPILOT_LOCK_POLL=1 verify_lock_acquire "$r" TICK-O
  waited=$((SECONDS - start))
  [ "$waited" -ge 1 ]                            # stood by, did not reclaim early
  [ "$(sed -n 2p "$r/.git/autopilot-verify.lock/owner")" = "TICK-O" ]
}

@test "verify_lock_release removes only our own lock" {
  r=$(make_src_repo)
  verify_lock_acquire "$r" TICK-1
  verify_lock_release "$r"
  [ ! -d "$r/.git/autopilot-verify.lock" ]
  mkdir "$r/.git/autopilot-verify.lock"
  printf '%s\n' "999999" > "$r/.git/autopilot-verify.lock/owner"
  verify_lock_release "$r"
  [ -d "$r/.git/autopilot-verify.lock" ]         # not ours — left alone
}

@test "restart_announce creates restart.json with epoch 1, then increments" {
  r=$(make_src_repo)
  restart_announce "$r" "autopilot:TICK-1"
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "restarting" ]
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "1" ]
  [ "$(jq -r .pid    "$r/.autopilot-state/restart.json")" = "$$" ]
  restart_announce "$r" "dev-setup"
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "2" ]
  [ "$(jq -r .actor  "$r/.autopilot-state/restart.json")" = "dev-setup" ]
}

@test "restart_ready flips status and keeps epoch" {
  r=$(make_src_repo)
  restart_announce "$r" "autopilot:TICK-1"
  restart_ready "$r"
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "ready" ]
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "1" ]
}

@test "restart_in_progress: live restarting=0, ready=1, dead writer=1, missing=1" {
  r=$(make_src_repo)
  run restart_in_progress "$r";  [ "$status" -ne 0 ]   # no file
  restart_announce "$r" "autopilot:TICK-1"             # pid $$ — alive
  run restart_in_progress "$r";  [ "$status" -eq 0 ]
  restart_ready "$r"
  run restart_in_progress "$r";  [ "$status" -ne 0 ]
  restart_announce "$r" x
  jq '.pid = 999999' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"
  run restart_in_progress "$r";  [ "$status" -ne 0 ]   # dead writer ignored
}

@test "restart_in_progress rejects pid 0 and non-numeric pid" {
  r=$(make_src_repo)
  restart_announce "$r" x
  jq '.pid = 0' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"
  run restart_in_progress "$r";  [ "$status" -ne 0 ]   # kill -0 0 always true — must not wedge
  restart_announce "$r" x
  jq '.pid = "abc"' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"
  run restart_in_progress "$r";  [ "$status" -ne 0 ]   # non-numeric pid ignored
}

@test "restart_is_foreign: own=1, live foreign=0, dead foreign=1, ready=1, missing=1" {
  r=$(make_src_repo)
  run restart_is_foreign "$r";  [ "$status" -ne 0 ]     # no file — no signal
  restart_announce "$r" "autopilot:TICK-1"              # ours: pid $$
  run restart_is_foreign "$r";  [ "$status" -ne 0 ]     # own announce is never foreign
  sleep 30 & sleeper=$!
  jq --argjson p "$sleeper" '.pid = $p' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"  # live foreign announcer
  run restart_is_foreign "$r";  [ "$status" -eq 0 ]
  kill "$sleeper" 2>/dev/null; wait "$sleeper" 2>/dev/null || true
  jq '.pid = 999999' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"  # dead foreign announcer
  run restart_is_foreign "$r";  [ "$status" -ne 0 ]     # dead writer must not wedge standby
  restart_announce "$r" x
  restart_ready "$r"                                    # status=ready — restart over
  run restart_is_foreign "$r";  [ "$status" -ne 0 ]
}

@test "restart_ready leaves a foreign announcement untouched" {
  r=$(make_src_repo)
  restart_announce "$r" other-session
  jq '.pid = 999999' "$r/.autopilot-state/restart.json" > "$TMP/rj" \
    && mv "$TMP/rj" "$r/.autopilot-state/restart.json"   # simulate a foreign announcer
  restart_ready "$r"
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "restarting" ]
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "1" ]
}

@test "restart helpers are set -e safe (missing file, corrupt file, ready with no file)" {
  r=$(make_src_repo)
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/verify.sh'
    e=\$(restart_epoch '$r');  [ \"\$e\" = 0 ]      # missing file
    restart_ready '$r'                              # ready with no file
    mkdir -p '$r/.autopilot-state'
    echo garbage > '$r/.autopilot-state/restart.json'
    e=\$(restart_epoch '$r');  [ \"\$e\" = 0 ]      # corrupt file
    restart_ready '$r'                              # ready on corrupt file
    restart_announce '$r' set-e-actor               # announce over corrupt
    restart_ready '$r'
    echo done"
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "done" ]
}

@test "restart_epoch: 0 when missing or corrupt, N otherwise" {
  r=$(make_src_repo)
  [ "$(restart_epoch "$r")" = "0" ]
  restart_announce "$r" x
  [ "$(restart_epoch "$r")" = "1" ]
  echo garbage > "$r/.autopilot-state/restart.json"
  [ "$(restart_epoch "$r")" = "0" ]
}

@test "env_remediate: rc 1 instantly with no broadcast when AUTOPILOT_ENV_RESTART_CMD unset" {
  r="$TMP/repo"; mkdir -p "$r"
  unset AUTOPILOT_ENV_RESTART_CMD || true
  export AUTOPILOT_HEALTHCHECK="true"    # even a healthy env: no cmd means no remediation
  run env_remediate "$r" "autopilot:TICK-1"
  [ "$status" -ne 0 ]
  [ ! -f "$r/.autopilot-state/restart.json" ]
}

@test "env_remediate: restart cmd heals the env — rc 0, restarting→ready, epoch bumped" {
  r="$TMP/repo"; mkdir -p "$r"
  restart_announce "$r" earlier && restart_ready "$r"   # pre-existing epoch 1, ready
  export AUTOPILOT_HEALTHCHECK="test -f '$TMP/up'"
  export AUTOPILOT_ENV_RESTART_CMD="touch '$TMP/up'"
  export AUTOPILOT_ENV_RESTART_WAIT=5
  run env_remediate "$r" "autopilot:TICK-1"
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "ready" ]
  [ "$(jq -r .epoch  "$r/.autopilot-state/restart.json")" = "2" ]     # our announce bumped it
  [ "$(jq -r .actor  "$r/.autopilot-state/restart.json")" = "autopilot:TICK-1" ]
}

@test "env_remediate: a failing restart cmd is not fatal when the env comes up anyway" {
  r="$TMP/repo"; mkdir -p "$r"
  export AUTOPILOT_HEALTHCHECK="true"
  export AUTOPILOT_ENV_RESTART_CMD="false"     # cmd fails; poll still finds health
  export AUTOPILOT_ENV_RESTART_WAIT=5
  run env_remediate "$r" "autopilot:TICK-1"
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "ready" ]
}

@test "env_remediate: env never heals — rc 1 and restart.json still flipped to ready" {
  r="$TMP/repo"; mkdir -p "$r"
  export AUTOPILOT_HEALTHCHECK="false"
  export AUTOPILOT_ENV_RESTART_CMD="true"
  export AUTOPILOT_ENV_RESTART_WAIT=1          # small WAIT must keep the poll short
  run env_remediate "$r" "autopilot:TICK-1"
  [ "$status" -ne 0 ]
  [ "$(jq -r .status "$r/.autopilot-state/restart.json")" = "ready" ]  # no stuck restarting
}

@test "env_remediate is set -e safe as a condition (incl. garbage WAIT)" {
  r="$TMP/repo"; mkdir -p "$r"
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/verify.sh'
    unset AUTOPILOT_ENV_RESTART_CMD || true
    if env_remediate '$r' actor >/dev/null; then echo healed; else echo skipped; fi
    export AUTOPILOT_HEALTHCHECK=true AUTOPILOT_ENV_RESTART_CMD=true
    export AUTOPILOT_ENV_RESTART_WAIT=garbage   # non-numeric must sanitize, not errexit
    if env_remediate '$r' actor >/dev/null; then echo healed; else echo skipped; fi
    echo done"
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-3]}" = "skipped" ]
  [ "${lines[${#lines[@]}-2]}" = "healed" ]
  [ "${lines[${#lines[@]}-1]}" = "done" ]
}

@test "full-verify gate skips loudly when no AUTOPILOT_VERIFY_CMD is pinned" {
  # The merged-main gate runs in bash, not an agent, so it cannot discover a
  # command. With none pinned it must WARN and continue — never silently claim
  # an ungated merge passed verification.
  r=$(make_src_repo)
  run bash -c "set -euo pipefail
    source '$LIB_DIR/ui.sh'; source '$LIB_DIR/config.sh'; source '$LIB_DIR/verify.sh'
    AUTOPILOT_VERIFY_CMD=''
    if [[ -z \"\${AUTOPILOT_VERIFY_CMD:-}\" ]]; then
      log_warn 'No AUTOPILOT_VERIFY_CMD set — skipping the merged-main verify gate (set it in .autopilotrc to gate merges).'
    else
      eval \"\$AUTOPILOT_VERIFY_CMD\"
    fi
    echo reached-next-step"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipping the merged-main verify gate"* ]]
  [[ "$output" == *reached-next-step* ]]
}
