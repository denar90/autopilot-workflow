#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/config.sh"
  source "$LIB_DIR/verify.sh"
  TMP="$(mktemp -d)"
}

teardown() {
  rm -rf "$TMP"
}

@test "browser_available false when AUTOPILOT_BROWSER_CMD empty" {
  export AUTOPILOT_BROWSER_CMD=""
  run browser_available
  [ "$status" -ne 0 ]
}

@test "browser_available false when binary not on PATH" {
  export AUTOPILOT_BROWSER_CMD="definitely-not-a-real-browser-xyz"
  run browser_available
  [ "$status" -ne 0 ]
}

@test "browser_available true when first word resolves on PATH" {
  export AUTOPILOT_BROWSER_CMD="env mcp"
  run browser_available
  [ "$status" -eq 0 ]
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
