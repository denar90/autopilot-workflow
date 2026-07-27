#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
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
