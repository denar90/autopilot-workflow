#!/usr/bin/env bats

load helpers

setup() {
  source "$LIB_DIR/ui.sh"
  source "$LIB_DIR/linear.sh"
}

@test "linear_parse_ticket from canonical URL" {
  run linear_parse_ticket "https://linear.app/trayo/issue/TRA-550/add-foo-bar"
  [ "$status" -eq 0 ]
  [ "$output" = "TRA-550" ]
}

@test "linear_parse_ticket from URL with no slug" {
  run linear_parse_ticket "https://linear.app/trayo/issue/TRA-12"
  [ "$status" -eq 0 ]
  [ "$output" = "TRA-12" ]
}

@test "linear_parse_ticket from bare identifier" {
  run linear_parse_ticket "TRA-550"
  [ "$status" -eq 0 ]
  [ "$output" = "TRA-550" ]
}

@test "linear_parse_ticket uppercases prefix" {
  run linear_parse_ticket "https://linear.app/foo/issue/abc-1/hi"
  [ "$status" -eq 0 ]
  [ "$output" = "ABC-1" ]
}

@test "linear_parse_ticket rejects empty input" {
  run linear_parse_ticket ""
  [ "$status" -ne 0 ]
}

@test "linear_parse_ticket rejects nonsense" {
  run linear_parse_ticket "https://example.com/foo"
  [ "$status" -ne 0 ]
}

@test "linear_parse_slug from URL with slug" {
  run linear_parse_slug "https://linear.app/trayo/issue/TRA-550/add-foo-bar"
  [ "$status" -eq 0 ]
  [ "$output" = "add-foo-bar" ]
}

@test "linear_parse_slug returns empty for URL without slug" {
  run linear_parse_slug "https://linear.app/trayo/issue/TRA-550"
  [ "$status" -eq 0 ]
  [ "$output" = "" ]
}

@test "linear_branch_name composes ticket + slug" {
  run linear_branch_name "TRA-550" "add-foo-bar"
  [ "$output" = "feature/tra-550-add-foo-bar" ]
}

@test "linear_branch_name omits slug when empty" {
  run linear_branch_name "TRA-550" ""
  [ "$output" = "feature/tra-550" ]
}

@test "linear_extract_image_urls pulls markdown + uploads + attachment images, ignores non-image links" {
  cat > "$BATS_TEST_TMPDIR/ticket.json" <<'JSON'
{
  "description": "Design ![mock](https://uploads.linear.app/abc/def/mock) and spec https://example.com/spec.png . Figma https://www.figma.com/file/xyz",
  "attachments": {"nodes": [
    {"url": "https://example.com/screen.jpg", "title": "screen"},
    {"url": "https://github.com/foo/pull/1", "title": "pr"}
  ]}
}
JSON
  run linear_extract_image_urls "$BATS_TEST_TMPDIR/ticket.json"
  [ "$status" -eq 0 ] \
    && echo "$output" | grep -q 'uploads.linear.app/abc/def/mock' \
    && echo "$output" | grep -q 'example.com/spec.png' \
    && echo "$output" | grep -q 'example.com/screen.jpg' \
    && ! echo "$output" | grep -q 'figma.com' \
    && ! echo "$output" | grep -q 'github.com'
}

@test "linear_extract_image_urls is empty when the ticket has no images" {
  echo '{"description":"Just text. Figma https://www.figma.com/file/xyz","attachments":{"nodes":[]}}' \
    > "$BATS_TEST_TMPDIR/ticket.json"
  run linear_extract_image_urls "$BATS_TEST_TMPDIR/ticket.json"
  [ -z "$output" ]
}

@test "linear_extract_image_urls also scans comment bodies" {
  cat > "$BATS_TEST_TMPDIR/ticket.json" <<'JSON'
{
  "description": "Original spec, no images. Figma https://www.figma.com/file/xyz",
  "attachments": {"nodes": []},
  "comments": {"nodes": [
    {"body": "Updated mock ![new](https://uploads.linear.app/ghi/jkl/newmock)", "createdAt": "2026-09-01T00:00:00Z"},
    {"body": "and the error state https://example.com/error.png", "createdAt": "2026-09-02T00:00:00Z"},
    {"body": "unrelated PR https://github.com/foo/pull/2", "createdAt": "2026-09-03T00:00:00Z"}
  ]}
}
JSON
  run linear_extract_image_urls "$BATS_TEST_TMPDIR/ticket.json"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'uploads.linear.app/ghi/jkl/newmock'
  echo "$output" | grep -q 'example.com/error.png'
  ! echo "$output" | grep -q 'github.com'
  ! echo "$output" | grep -q 'figma.com'
}

@test "linear_extract_image_urls tolerates a ticket with no comments key" {
  echo '{"description":"See https://example.com/a.png","attachments":{"nodes":[]}}' \
    > "$BATS_TEST_TMPDIR/ticket.json"
  run linear_extract_image_urls "$BATS_TEST_TMPDIR/ticket.json"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'example.com/a.png'
}

@test "linear API query requests the comment thread oldest-first" {
  # The fetched schema is the contract prompts/02-research.md and 07a rely on:
  # a dropped comments field would silently narrow the spec agents see.
  grep -q 'comments(first:50){nodes{body createdAt user{displayName}}}' \
    "$LIB_DIR/linear.sh"
}

# --- References -------------------------------------------------------------

_ticket_with_links() {
  jq -n '{identifier:"TRA-1",title:"t",url:"https://linear.app/trayo/issue/TRA-1/t",
    description:"See https://linear.app/trayo/document/spec-abc-11111111-2222-3333-4444-555555555555 and the shot https://uploads.linear.app/x/y.png plus https://github.com/o/r/pull/9 .",
    comments:{nodes:[{body:"Also https://example.com/api-notes",createdAt:"2026-01-01"}]},
    attachments:{nodes:[{url:"https://figma.com/file/abc",title:"Design"}]}}' > "$1"
}

@test "reference extraction takes links from body, comments and attachments" {
  _ticket_with_links "$BATS_TEST_TMPDIR/t.json"
  run linear_extract_reference_urls "$BATS_TEST_TMPDIR/t.json"
  [[ "$output" == *"linear.app/trayo/document/spec-abc"* ]]
  [[ "$output" == *"github.com/o/r/pull/9"* ]]
  [[ "$output" == *"example.com/api-notes"* ]]
  [[ "$output" == *"figma.com/file/abc"* ]]
}

@test "reference extraction skips images and the ticket's own URL" {
  _ticket_with_links "$BATS_TEST_TMPDIR/t.json"
  run linear_extract_reference_urls "$BATS_TEST_TMPDIR/t.json"
  # The .png is already downloaded as a criteria image; fetching it twice as a
  # reference would put a binary in front of the research agent.
  [[ "$output" != *"uploads.linear.app/x/y.png"* ]]
  [[ "$output" != *"issue/TRA-1/t"* ]]
}

@test "trailing punctuation is not part of the URL" {
  _ticket_with_links "$BATS_TEST_TMPDIR/t.json"
  run linear_extract_reference_urls "$BATS_TEST_TMPDIR/t.json"
  [[ "$output" != *"pull/9 ."* ]]
  [[ "$output" == *"pull/9"* ]]
}

@test "each link kind is routed to a fetcher that can actually reach it" {
  [ "$(_linear_ref_kind https://linear.app/t/document/spec-abc)" = linear-document ]
  [ "$(_linear_ref_kind https://linear.app/t/issue/TRA-9/x)" = linear-issue ]
  [ "$(_linear_ref_kind https://uploads.linear.app/a/b.pdf)" = linear-upload ]
  [ "$(_linear_ref_kind https://github.com/o/r/pull/3)" = github-pr ]
  [ "$(_linear_ref_kind https://github.com/o/r/issues/3)" = github-issue ]
  [ "$(_linear_ref_kind https://example.com/spec)" = web ]
}

@test "a document id is recovered from a Linear slug" {
  run _linear_document_id "https://linear.app/t/document/spec-abc-11111111-2222-3333-4444-555555555555"
  [ "$output" = "11111111-2222-3333-4444-555555555555" ]
}

@test "fetched references land on disk and are recorded in the ticket" {
  _ticket_with_links "$BATS_TEST_TMPDIR/t.json"
  # Stub the per-URL fetch: the routing, recording and capping are what this
  # tests; the network calls themselves are not ours to verify.
  _linear_fetch_one() { printf 'content of %s\n' "$1" > "$3"; }
  linear_fetch_references "$BATS_TEST_TMPDIR/t.json" "$BATS_TEST_TMPDIR/refs"
  [ "$(jq '.references | length' "$BATS_TEST_TMPDIR/t.json")" -eq 4 ]
  [ "$(jq -r '.references[] | select(.kind=="github-pr") | .fetched' "$BATS_TEST_TMPDIR/t.json")" = true ]
  path=$(jq -r '.references[] | select(.kind=="linear-document") | .path' "$BATS_TEST_TMPDIR/t.json")
  [ -s "$path" ]
  # The attachment's own title is kept: it is often the only description of what
  # the link is for.
  [ "$(jq -r '.references[] | select(.url|test("figma")) | .title' "$BATS_TEST_TMPDIR/t.json")" = Design ]
}

@test "an unreachable link is recorded as unfetched, not silently dropped" {
  _ticket_with_links "$BATS_TEST_TMPDIR/t.json"
  _linear_fetch_one() { [[ "$1" == *api-notes ]] && return 1; printf 'ok\n' > "$3"; }
  linear_fetch_references "$BATS_TEST_TMPDIR/t.json" "$BATS_TEST_TMPDIR/refs"
  # Research is told to name the gap in Constraints; it can only do that if the
  # failure survives into the ticket.
  [ "$(jq -r '.references[] | select(.url|test("api-notes")) | .fetched' "$BATS_TEST_TMPDIR/t.json")" = false ]
  [ "$(jq -r '.references[] | select(.url|test("api-notes")) | .path // "none"' "$BATS_TEST_TMPDIR/t.json")" = none ]
  [ "$(jq '[.references[] | select(.fetched)] | length' "$BATS_TEST_TMPDIR/t.json")" -eq 3 ]
}

@test "a ticket linking a hundred pages does not fetch a hundred pages" {
  jq -n '{identifier:"TRA-2",url:"u",description:(["x"] + [range(0;40) | "https://example.com/p\(.)"] | join(" ")),
          comments:{nodes:[]},attachments:{nodes:[]}}' > "$BATS_TEST_TMPDIR/t.json"
  _linear_fetch_one() { printf 'ok\n' > "$3"; }
  AUTOPILOT_MAX_REFERENCES=5 linear_fetch_references "$BATS_TEST_TMPDIR/t.json" "$BATS_TEST_TMPDIR/refs"
  [ "$(jq '.references | length' "$BATS_TEST_TMPDIR/t.json")" -eq 5 ]
}

@test "an untitled reference does not wipe out the record" {
  # `{title: ($t|select(...))}` yields no object at all when the title is empty,
  # which dropped the row and every row already accumulated.
  jq -n '{url:"u",description:"https://example.com/a and https://example.com/b",
          comments:{nodes:[]},attachments:{nodes:[]}}' > "$BATS_TEST_TMPDIR/t.json"
  _linear_fetch_one() { printf 'ok\n' > "$3"; }
  linear_fetch_references "$BATS_TEST_TMPDIR/t.json" "$BATS_TEST_TMPDIR/refs"
  [ "$(jq '.references | length' "$BATS_TEST_TMPDIR/t.json")" -eq 2 ]
  [ "$(jq -r '.references[0] | has("title")' "$BATS_TEST_TMPDIR/t.json")" = false ]
}

@test "a ticket with no links is left untouched" {
  jq -n '{identifier:"TRA-3",url:"u",description:"no links here",comments:{nodes:[]},attachments:{nodes:[]}}' \
    > "$BATS_TEST_TMPDIR/t.json"
  linear_fetch_references "$BATS_TEST_TMPDIR/t.json" "$BATS_TEST_TMPDIR/refs"
  [ "$(jq -r '.references // "absent"' "$BATS_TEST_TMPDIR/t.json")" = absent ]
}
