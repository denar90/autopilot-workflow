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
