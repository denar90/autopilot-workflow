#!/usr/bin/env bash
# Linear URL parsing and ticket fetch helpers.

linear_parse_ticket() {
  local input="${1:-}"
  [[ -z "$input" ]] && return 1
  local id=""
  if [[ "$input" =~ ^[A-Za-z]+-[0-9]+$ ]]; then
    id="$input"
  elif [[ "$input" =~ /issue/([A-Za-z]+-[0-9]+) ]]; then
    id="${BASH_REMATCH[1]}"
  else
    return 1
  fi
  echo "$id" | tr '[:lower:]' '[:upper:]'
}

linear_parse_slug() {
  local input="${1:-}"
  if [[ "$input" =~ /issue/[A-Za-z]+-[0-9]+/([A-Za-z0-9._-]+) ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    echo ""
  fi
}

# linear_fetch_via_api <TICKET_ID> <out_json_path>
# Direct REST/GraphQL fetch using $LINEAR_API_KEY. Workspace-portable: works
# against whatever workspace the key authorizes, regardless of which workspace
# the agent's Linear MCP is connected to. Schema matches what
# prompts/01-worktree-fetch.md documents: identifier, title, description,
# state, url, team, comments. Comments are fetched because clarifications and
# revised acceptance criteria routinely land there rather than in the body;
# oldest-first so a later comment reads as superseding an earlier one.
linear_fetch_via_api() {
  local ticket="$1" out="$2"
  local body resp tmp
  body=$(jq -n --arg id "$ticket" '{
    query: "query($id:String!){issue(id:$id){identifier title description url state{name type} team{key name} attachments{nodes{url title}} comments(first:50){nodes{body createdAt user{displayName}}}}}",
    variables: {id: $id}
  }')
  resp=$(curl -sS --max-time 15 -X POST https://api.linear.app/graphql \
    -H "Authorization: $LINEAR_API_KEY" \
    -H "Content-Type: application/json" \
    --data "$body") || { log_err "Linear API request failed for $ticket"; return 1; }

  if echo "$resp" | jq -e '.errors' >/dev/null 2>&1; then
    log_err "Linear API returned errors: $(echo "$resp" | jq -c '.errors')"
    return 1
  fi

  if [[ "$(echo "$resp" | jq -r '.data.issue // empty')" == "" ]]; then
    log_err "Linear API: ticket '$ticket' not found (or not visible to this API key)"
    return 1
  fi

  # Sort the thread oldest-first here rather than trusting the connection's
  # default ordering: every prompt downstream resolves description/comment
  # conflicts by "later wins", so the order is load-bearing.
  tmp=$(mktemp)
  echo "$resp" | jq '.data.issue
    | .comments.nodes = ([(.comments.nodes // [])[]] | sort_by(.createdAt // ""))' \
    > "$tmp"
  mv -f "$tmp" "$out"
}

# linear_extract_image_urls <ticket.json>
# Emit (one per line, deduped) the reference-image URLs for a ticket: images
# embedded in the description or in any comment (`uploads.linear.app/...` and
# any `*.png/jpg/...` links) plus attachment URLs that look like images.
# Non-image links (Figma, PRs, etc.) are deliberately excluded. Comments are
# scanned because a screenshot pasted into the thread is just as much a
# reference image as one in the body.
linear_extract_image_urls() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  local prose
  prose=$(jq -r '[.description // ""] + [(.comments.nodes // [])[].body // ""] | join("\n")' "$f" 2>/dev/null)
  {
    printf '%s\n' "$prose" | grep -oE 'https://uploads\.linear\.app/[^ )"'"'"']+'
    printf '%s\n' "$prose" | grep -oiE 'https?://[^ )"'"'"']+\.(png|jpe?g|gif|webp)'
    jq -r '(.attachments.nodes // [])[].url // empty' "$f" 2>/dev/null \
      | grep -oiE 'https?://[^ )"'"'"']+\.(png|jpe?g|gif|webp)'
  } 2>/dev/null | sort -u
}

# linear_fetch_criteria_images <ticket.json> <out-dir>
# Download the ticket's reference images (see linear_extract_image_urls) into
# <out-dir> and record the local paths in <ticket.json> as `.criteria_images`.
# Best-effort: a failed download is warned and skipped, never fatal. Needs
# $LINEAR_API_KEY to authorize uploads.linear.app assets.
linear_fetch_criteria_images() {
  local f="$1" dir="$2" urls n=0 saved=() dest
  urls=$(linear_extract_image_urls "$f")
  [[ -z "$urls" ]] && return 0
  mkdir -p "$dir"
  while IFS= read -r url; do
    [[ -z "$url" ]] && continue
    n=$((n + 1))
    dest="$dir/criteria-${n}"
    if curl -fsSL --max-time 30 -H "Authorization: ${LINEAR_API_KEY:-}" "$url" -o "$dest" 2>/dev/null; then
      saved+=("$dest")
      log_info "Saved reference image: $dest"
    else
      log_warn "Could not download reference image: $url"
    fi
  done <<< "$urls"
  if [[ ${#saved[@]} -gt 0 ]]; then
    local tmp; tmp=$(mktemp)
    printf '%s\n' "${saved[@]}" | jq -R . | jq -s --slurpfile t <(cat "$f") \
      '$t[0] + {criteria_images: .}' > "$tmp" && mv -f "$tmp" "$f"
  fi
}

# linear_fetch <TICKET_ID> <out_json_path>
# Prefers the REST API path when LINEAR_API_KEY is set (workspace-portable).
# Falls back to the agent's Linear MCP otherwise.
linear_fetch() {
  local ticket="$1" out="$2"
  mkdir -p "$(dirname "$out")" "${WT}/.autopilot/logs"

  if [[ -n "${LINEAR_API_KEY:-}" ]]; then
    set_term_title "${ticket} · linear-fetch (api)"
    if linear_fetch_via_api "$ticket" "$out"; then
      return 0
    fi
    log_warn "Linear API fetch failed for $ticket; falling back to agent MCP"
  else
    log_warn "LINEAR_API_KEY not set — using the agent's Linear MCP, which must already be authenticated."
    log_warn "Interactive OAuth does not work in headless/--full runs. Set LINEAR_API_KEY for the REST path."
  fi

  local rendered="${WT}/.autopilot/prompts/01-worktree-fetch.md"
  mkdir -p "$(dirname "$rendered")"
  TICKET="$ticket" OUT="$out" render_prompt \
    "${AUTOPILOT_ROOT}/prompts/01-worktree-fetch.md" "$rendered"
  set_term_title "${ticket} · linear-fetch (mcp)"
  # shellcheck disable=SC2086
  ( cd "$WT" && eval $AUTOPILOT_AGENT_CMD ) < "$rendered" 2>&1 \
    | tee "$WT/.autopilot/logs/01-worktree-fetch.log" \
    | agent_pretty
  if [[ ! -s "$out" ]]; then
    log_err "Linear fetch did not produce $out. Check that the agent's Linear MCP is installed and authenticated, or set LINEAR_API_KEY for the REST path."
    return 1
  fi
  state_add_cost "$WT/.autopilot/logs/01-worktree-fetch.log"
}

linear_branch_name() {
  local ticket
  ticket=$(echo "$1" | tr '[:upper:]' '[:lower:]')
  local slug="${2:-}"
  if [[ -z "$slug" ]]; then
    echo "feature/${ticket}"
  else
    echo "feature/${ticket}-${slug}"
  fi
}

# --- References -------------------------------------------------------------
#
# A ticket's links are part of its spec: a linked design doc, the PR that
# introduced the bug, the Linear document holding the real acceptance criteria.
# The agent cannot follow them on its own — the factory's codex has no web tool
# and no MCP, and uploads.linear.app needs the API key — so they are fetched
# here and left on disk for research to read.

# linear_extract_reference_urls <ticket.json>
# Every http(s) URL in the description, the comment thread, and the attachment
# list, minus the images linear_fetch_criteria_images already downloads and the
# ticket's own URL. Deduped, order-stable.
linear_extract_reference_urls() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  local prose self images
  prose=$(jq -r '[.description // ""] + [(.comments.nodes // [])[].body // ""] | join("\n")' "$f" 2>/dev/null)
  self=$(jq -r '.url // empty' "$f" 2>/dev/null)
  images=$(linear_extract_image_urls "$f")
  {
    printf '%s\n' "$prose" | grep -oE 'https?://[^ )"<>'"'"']+'
    jq -r '(.attachments.nodes // [])[].url // empty' "$f" 2>/dev/null
  } 2>/dev/null \
    | sed 's/[.,;:]*$//' \
    | grep -v '^$' \
    | { [[ -n "$images" ]] && grep -Fxv -f <(printf '%s\n' "$images") || cat; } \
    | { [[ -n "$self" ]] && grep -Fxv "$self" || cat; } \
    | awk '!seen[$0]++'
}

# _linear_ref_kind <url> — how to fetch it. Kept separate from the fetching so
# the classification is testable without a network.
_linear_ref_kind() {
  case "$1" in
    *linear.app/*/document/*)      printf 'linear-document' ;;
    *linear.app/*/issue/*)         printf 'linear-issue' ;;
    *uploads.linear.app/*)         printf 'linear-upload' ;;
    *github.com/*/pull/*)          printf 'github-pr' ;;
    *github.com/*/issues/*)        printf 'github-issue' ;;
    http://*|https://*)            printf 'web' ;;
    *)                             printf 'unknown' ;;
  esac
}

# _linear_document_id <url> — the uuid Linear puts at the end of a document
# slug, which is what the GraphQL API keys on.
_linear_document_id() {
  printf '%s' "$1" | grep -oE '[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}' | head -1
}

# _linear_fetch_one <url> <kind> <dest> — best-effort; rc 0 when <dest> was
# written. Every path is bounded in time and size: a ticket linking a 2GB file
# must not stall the run.
_linear_fetch_one() {
  local url="$1" kind="$2" dest="$3" id q
  case "$kind" in
    linear-document)
      id=$(_linear_document_id "$url") || return 1
      [[ -n "$id" ]] || return 1
      q=$(jq -n --arg id "$id" '{query:"query($id:String!){document(id:$id){title content url}}",variables:{id:$id}}')
      curl -sS --max-time 20 -X POST https://api.linear.app/graphql \
        -H "Authorization: ${LINEAR_API_KEY:-}" -H "Content-Type: application/json" \
        --data "$q" 2>/dev/null \
        | jq -e -r '.data.document | select(. != null) | "# \(.title)\n\n\(.content // "")"' > "$dest" 2>/dev/null
      ;;
    linear-issue)
      id=$(printf '%s' "$url" | grep -oE '[A-Z]+-[0-9]+' | head -1)
      [[ -n "$id" ]] || return 1
      q=$(jq -n --arg id "$id" '{query:"query($id:String!){issue(id:$id){identifier title description state{name}}}",variables:{id:$id}}')
      curl -sS --max-time 20 -X POST https://api.linear.app/graphql \
        -H "Authorization: ${LINEAR_API_KEY:-}" -H "Content-Type: application/json" \
        --data "$q" 2>/dev/null \
        | jq -e -r '.data.issue | select(. != null) | "# \(.identifier) \(.title)\n\nState: \(.state.name // "?")\n\n\(.description // "")"' > "$dest" 2>/dev/null
      ;;
    linear-upload)
      curl -fsSL --max-time 30 --max-filesize 5000000 \
        -H "Authorization: ${LINEAR_API_KEY:-}" "$url" -o "$dest" 2>/dev/null
      ;;
    github-pr|github-issue)
      command -v gh >/dev/null 2>&1 || return 1
      # `gh` authenticates against private repos the way curl cannot.
      if [[ "$kind" == github-pr ]]; then
        gh pr view "$url" --json title,body,state,files 2>/dev/null \
          | jq -e -r '"# \(.title)\n\nState: \(.state)\n\nFiles: \((.files // []) | map(.path) | join(", "))\n\n\(.body // "")"' > "$dest" 2>/dev/null
      else
        gh issue view "$url" --json title,body,state 2>/dev/null \
          | jq -e -r '"# \(.title)\n\nState: \(.state)\n\n\(.body // "")"' > "$dest" 2>/dev/null
      fi
      ;;
    web)
      curl -fsSL --max-time 20 --max-filesize 2000000 "$url" -o "$dest" 2>/dev/null
      ;;
    *) return 1 ;;
  esac
  [[ -s "$dest" ]]
}

# linear_fetch_references <ticket.json> <out-dir>
# Fetch every reference the ticket links and record the results in the ticket
# as `.references` — url, title, kind, local path, and, when a fetch failed,
# why. A failure is recorded rather than hidden: research must be able to say
# "the linked spec was unreachable" instead of quietly planning without it.
linear_fetch_references() {
  local f="$1" dir="$2" urls n=0 max="${AUTOPILOT_MAX_REFERENCES:-15}" url kind dest rows tmp title
  urls=$(linear_extract_reference_urls "$f")
  [[ -z "$urls" ]] && return 0
  mkdir -p "$dir"
  rows=$(mktemp)
  printf '[]' > "$rows"
  while IFS= read -r url; do
    [[ -z "$url" ]] && continue
    n=$((n + 1))
    if [[ "$n" -gt "$max" ]]; then
      log_warn "Ticket links more than $max references — stopping at $max (raise AUTOPILOT_MAX_REFERENCES)."
      break
    fi
    kind=$(_linear_ref_kind "$url")
    dest="$dir/ref-${n}"
    title=$(jq -r --arg u "$url" '(.attachments.nodes // [])[] | select(.url == $u) | .title // empty' "$f" 2>/dev/null | head -1)
    if _linear_fetch_one "$url" "$kind" "$dest"; then
      log_info "Fetched reference ($kind): $url"
      tmp=$(mktemp)
      # The title key is added by merging, not by `select`: inside an object
      # constructor an empty `select` yields no object at all, which silently
      # drops the whole row (and every row already accumulated).
      jq --arg u "$url" --arg k "$kind" --arg p "$dest" --arg t "$title" \
        '. + [{url:$u,kind:$k,path:$p,fetched:true}
              + (if $t == "" then {} else {title:$t} end)]' "$rows" > "$tmp" \
        && [[ -s "$tmp" ]] && mv -f "$tmp" "$rows"
    else
      rm -f "$dest"
      log_warn "Could not fetch reference ($kind): $url"
      tmp=$(mktemp)
      jq --arg u "$url" --arg k "$kind" --arg t "$title" \
        '. + [{url:$u,kind:$k,fetched:false}
              + (if $t == "" then {} else {title:$t} end)]' "$rows" > "$tmp" \
        && [[ -s "$tmp" ]] && mv -f "$tmp" "$rows"
    fi
  done <<< "$urls"
  tmp=$(mktemp)
  jq --slurpfile r "$rows" '. + {references: $r[0]}' "$f" > "$tmp" && mv -f "$tmp" "$f"
  rm -f "$rows"
}
