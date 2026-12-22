#!/usr/bin/env bash
#
# Shared helpers for setup-jfrog.sh and teardown-jfrog.sh. Source this file;
# do not execute it. The caller must set SCRIPT_DIR (the scripts/ directory)
# and DRY_RUN before calling common_init.
#
# All JFrog traffic goes through `jf api` against the server named by
# JF_SERVER_ID, never against any other configured server.

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Initialisation ---------------------------------------------------------
common_init() {
  PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
  cd "$PROJECT_DIR"

  # Values in .env override variables already set in the calling shell.
  if [ -f .env ]; then
    set -a
    # shellcheck disable=SC1091
    . ./.env
    set +a
  fi

  local tool
  for tool in jf jq; do
    command -v "$tool" >/dev/null 2>&1 || fail "'$tool' is required but not on PATH"
  done

  : "${JF_SERVER_ID:?Set JF_SERVER_ID (see 'jf config show')}"
  jf config show "$JF_SERVER_ID" >/dev/null 2>&1 \
    || fail "JFrog CLI server '$JF_SERVER_ID' is not configured (run 'jf config show')"

  if [ -z "${BUILD_NAME:-}" ] && [ -f package.json ]; then
    BUILD_NAME="$(jq -r '.name' package.json)"
  fi

  NPM_REMOTE_URL="${NPM_REMOTE_URL:-https://registry.npmjs.org}"
  SKIP_XRAY="${SKIP_XRAY:-false}"
  DRY_RUN="${DRY_RUN:-false}"
  STATE_FILE="$PROJECT_DIR/.jfrog/setup-state.json"

  JF_TMP="$(mktemp -d)"
  trap 'rm -rf "$JF_TMP"' EXIT

  if [ "$DRY_RUN" = "true" ]; then
    warn "DRY RUN: read-only calls are made, nothing is created, changed or deleted"
  fi
}

require_vars() {
  : "${NPM_RESOLVE_REPO:?Set NPM_RESOLVE_REPO (npm remote repo that proxies the public registry)}"
  : "${NPM_DEPLOY_REPO:?Set NPM_DEPLOY_REPO (npm local repo the app is published to)}"
  : "${BUILD_NAME:?Set BUILD_NAME (or provide package.json with a name)}"
  [ "$NPM_RESOLVE_REPO" != "$NPM_DEPLOY_REPO" ] \
    || fail "NPM_RESOLVE_REPO and NPM_DEPLOY_REPO must be different repositories"
}

# --- API plumbing -----------------------------------------------------------
# api_call <outfile> <jf api args...>
# Body goes to <outfile>; stderr (HTTP status, warnings) goes to $JF_TMP/api.err.
# Returns jf's exit status (non-zero for any non-2xx response).
api_call() {
  local out="$1"
  shift
  jf api --server-id "$JF_SERVER_ID" "$@" >"$out" 2>"$JF_TMP/api.err"
}

# api_mutate <outfile> <jf api args...>: like api_call but a no-op in dry-run.
api_mutate() {
  local out="$1"
  shift
  if [ "$DRY_RUN" = "true" ]; then
    info "[dry-run] jf api $*"
    : >"$out"
    return 0
  fi
  api_call "$out" "$@"
}

# api_fail <message> [bodyfile]: print the failure context and exit.
api_fail() {
  local msg="$1" body="${2:-}"
  {
    echo "error: $msg"
    grep -E 'Http Status|Warn|Error' "$JF_TMP/api.err" || true
    if [ -n "$body" ] && [ -s "$body" ]; then
      head -c 800 "$body"
      echo
    fi
  } >&2
  exit 1
}

# --- Local state (what setup created, so teardown only removes that) --------
state_update() {
  [ "$DRY_RUN" = "true" ] && return 0
  mkdir -p "$(dirname "$STATE_FILE")"
  [ -f "$STATE_FILE" ] || echo '{}' >"$STATE_FILE"
  jq "$@" "$STATE_FILE" >"$JF_TMP/state.new" && cp "$JF_TMP/state.new" "$STATE_FILE"
}

# --- Artifactory repositories -----------------------------------------------
fetch_repo_list() {
  api_call "$JF_TMP/repos.json" /artifactory/api/repositories \
    || api_fail "could not list repositories on '$JF_SERVER_ID'" "$JF_TMP/repos.json"
}

# repo_field <key> <jq field>: prints the field from the cached list, or nothing.
repo_field() {
  jq -r --arg k "$1" --arg f "$2" '[.[] | select(.key == $k)][0][$f] // empty' "$JF_TMP/repos.json"
}

create_repo() {
  local key="$1" rclass="$2" body="$JF_TMP/create-$1.json"
  if [ "$rclass" = "remote" ]; then
    jq -n --arg k "$key" --arg u "$NPM_REMOTE_URL" '{
      key: $k, rclass: "remote", packageType: "npm", url: $u,
      repoLayoutRef: "npm-default", xrayIndex: true,
      description: "npm remote proxy (created by scripts/setup-jfrog.sh)"
    }' >"$body"
  else
    jq -n --arg k "$key" '{
      key: $k, rclass: "local", packageType: "npm",
      repoLayoutRef: "npm-default", xrayIndex: true,
      description: "npm local repository (created by scripts/setup-jfrog.sh)"
    }' >"$body"
  fi
  api_mutate "$JF_TMP/create.out" "/artifactory/api/repositories/$key" \
    -X PUT -H "Content-Type: application/json" --input "$body" \
    || api_fail "failed to create $rclass repository '$key'" "$JF_TMP/create.out"
}

# ensure_repo <key> <local|remote>: create when missing, otherwise verify it.
ensure_repo() {
  local key="$1" rclass="$2" ptype existing_class
  ptype="$(repo_field "$key" packageType | tr '[:upper:]' '[:lower:]')"

  if [ -z "$ptype" ]; then
    info "creating $rclass npm repository '$key'"
    create_repo "$key" "$rclass"
    state_update --arg s "$JF_SERVER_ID" --arg k "$key" --arg c "$rclass" \
      '.serverId = $s | .createdRepos = (((.createdRepos // []) + [{key: $k, rclass: $c}]) | unique)'
    return 0
  fi

  [ "$ptype" = "npm" ] || fail "repository '$key' exists but is package type '$ptype', not npm"
  existing_class="$(repo_field "$key" type | tr '[:upper:]' '[:lower:]')"
  [ "$existing_class" = "$rclass" ] \
    || warn "repository '$key' is a ${existing_class} repo; expected ${rclass}. Leaving it as is."
  info "repository '$key' already exists (${existing_class}, npm); not modified"
}

# ensure_repo_xray_flag <key>: turn on Artifactory's xrayIndex flag if it is off.
ensure_repo_xray_flag() {
  local key="$1" flag
  # Not in the list fetched before ensure_repo => created this run, with xrayIndex on.
  if [ -z "$(repo_field "$key" key)" ]; then
    info "'$key': created with xrayIndex enabled"
    return 0
  fi
  api_call "$JF_TMP/repo-$key.json" "/artifactory/api/repositories/$key" \
    || api_fail "could not read configuration of '$key'" "$JF_TMP/repo-$key.json"
  flag="$(jq -r '.xrayIndex // false' "$JF_TMP/repo-$key.json")"
  if [ "$flag" = "true" ]; then
    info "'$key': xrayIndex already enabled"
    return 0
  fi
  info "'$key': enabling xrayIndex"
  api_mutate "$JF_TMP/flag.out" "/artifactory/api/repositories/$key" \
    -X POST -H "Content-Type: application/json" -d '{"xrayIndex": true}' \
    || api_fail "could not enable xrayIndex on '$key'" "$JF_TMP/flag.out"
  state_update --arg s "$JF_SERVER_ID" --arg k "$key" \
    '.serverId = $s | .xrayFlagEnabled = (((.xrayFlagEnabled // []) + [$k]) | unique)'
}

set_repo_xray_flag_off() {
  local key="$1"
  info "'$key': disabling xrayIndex"
  api_mutate "$JF_TMP/flag.out" "/artifactory/api/repositories/$key" \
    -X POST -H "Content-Type: application/json" -d '{"xrayIndex": false}' \
    || api_fail "could not disable xrayIndex on '$key'" "$JF_TMP/flag.out"
}

delete_repo() {
  local key="$1"
  info "deleting repository '$key' (and everything stored in it)"
  api_mutate "$JF_TMP/delete.out" "/artifactory/api/repositories/$key" -X DELETE \
    || api_fail "could not delete repository '$key'" "$JF_TMP/delete.out"
}

# --- Xray indexed resources -------------------------------------------------
# Xray's binMgr endpoints return {indexed_*: [...], non_indexed_*: [...]}.
# The semantics of PUT (replace vs. add) are not documented consistently, and
# on a shared instance a "replace" would drop everyone else's indexing. So the
# body is always the FULL merged list: it is correct under either semantics.

xray_ping() {
  api_call "$JF_TMP/xray-ping.out" /xray/api/v1/system/ping \
    || api_fail "Xray is not reachable on '$JF_SERVER_ID' (set SKIP_XRAY=true to skip Xray steps)" "$JF_TMP/xray-ping.out"
}

xray_fetch() {
  api_call "$JF_TMP/xray-$1.json" "/xray/api/v1/binMgr/default/$1" \
    || api_fail "could not read Xray indexed $1" "$JF_TMP/xray-$1.json"
}

# Bounded retry (3 attempts, 5s apart): Xray can take a few seconds to learn
# about a repository that was created moments ago.
xray_put() {
  local kind="$1" body="$2" attempt=1
  until api_mutate "$JF_TMP/xray-put.out" "/xray/api/v1/binMgr/default/$kind" \
          -X PUT -H "Content-Type: application/json" --input "$body"; do
    if [ "$attempt" -ge 3 ]; then
      api_fail "could not update Xray indexed $kind" "$JF_TMP/xray-put.out"
    fi
    warn "Xray update of $kind failed (attempt $attempt/3); retrying in 5s"
    attempt=$((attempt + 1))
    sleep 5
  done
}

# xray_index_repos <json array of {name,type,pkg_type}>
# Sets XRAY_CHANGED_REPOS to the entries that were newly indexed.
xray_index_repos() {
  local want="$1"
  xray_fetch repos
  XRAY_CHANGED_REPOS="$(jq -c --argjson want "$want" '
    . as $c | [ $want[] | select(.name as $n | (($c.indexed_repos // []) | map(.name) | index($n)) | not) ]
  ' "$JF_TMP/xray-repos.json")"

  if [ "$XRAY_CHANGED_REPOS" = "[]" ]; then
    info "Xray: repositories already indexed"
    return 0
  fi
  info "Xray: indexing repositories: $(jq -r 'map(.name) | join(", ")' <<<"$XRAY_CHANGED_REPOS")"
  jq -c --argjson m "$XRAY_CHANGED_REPOS" '{
    indexed_repos: ((.indexed_repos // []) + $m),
    non_indexed_repos: ((.non_indexed_repos // []) | map(select(.name as $n | ($m | map(.name) | index($n)) | not)))
  }' "$JF_TMP/xray-repos.json" >"$JF_TMP/xray-repos.body"
  xray_put repos "$JF_TMP/xray-repos.body"
  state_update --arg s "$JF_SERVER_ID" --argjson m "$XRAY_CHANGED_REPOS" \
    '.serverId = $s | .xrayIndexedRepos = (((.xrayIndexedRepos // []) + $m) | unique)'
}

# xray_unindex_repos <json array of {name,type,pkg_type}>
xray_unindex_repos() {
  local want="$1" present
  xray_fetch repos
  present="$(jq -c --argjson want "$want" '
    . as $c | [ $want[] | select(.name as $n | (($c.indexed_repos // []) | map(.name) | index($n))) ]
  ' "$JF_TMP/xray-repos.json")"
  if [ "$present" = "[]" ]; then
    info "Xray: none of the repositories are indexed"
    return 0
  fi
  info "Xray: removing repositories from indexing: $(jq -r 'map(.name) | join(", ")' <<<"$present")"
  jq -c --argjson p "$present" '{
    indexed_repos: ((.indexed_repos // []) | map(select(.name as $n | ($p | map(.name) | index($n)) | not))),
    non_indexed_repos: ((.non_indexed_repos // []) + $p)
  }' "$JF_TMP/xray-repos.json" >"$JF_TMP/xray-repos.body"
  xray_put repos "$JF_TMP/xray-repos.body"
}

# xray_index_builds <json array of build names>
xray_index_builds() {
  local want="$1"
  xray_fetch builds
  XRAY_CHANGED_BUILDS="$(jq -c --argjson want "$want" '
    . as $c | [ $want[] | select(. as $n | (($c.indexed_builds // []) | index($n)) | not) ]
  ' "$JF_TMP/xray-builds.json")"

  if [ "$XRAY_CHANGED_BUILDS" = "[]" ]; then
    info "Xray: builds already indexed"
    return 0
  fi
  info "Xray: indexing builds: $(jq -r 'join(", ")' <<<"$XRAY_CHANGED_BUILDS")"
  jq -c --argjson m "$XRAY_CHANGED_BUILDS" '{
    indexed_builds: ((.indexed_builds // []) + $m),
    non_indexed_builds: ((.non_indexed_builds // []) | map(select(. as $n | ($m | index($n)) | not)))
  }' "$JF_TMP/xray-builds.json" >"$JF_TMP/xray-builds.body"
  xray_put builds "$JF_TMP/xray-builds.body"
  state_update --arg s "$JF_SERVER_ID" --argjson m "$XRAY_CHANGED_BUILDS" \
    '.serverId = $s | .xrayIndexedBuilds = (((.xrayIndexedBuilds // []) + $m) | unique)'
}

# xray_unindex_builds <json array of build names>
xray_unindex_builds() {
  local want="$1" present
  xray_fetch builds
  present="$(jq -c --argjson want "$want" '
    . as $c | [ $want[] | select(. as $n | (($c.indexed_builds // []) | index($n))) ]
  ' "$JF_TMP/xray-builds.json")"
  if [ "$present" = "[]" ]; then
    info "Xray: none of the builds are indexed"
    return 0
  fi
  info "Xray: removing builds from indexing: $(jq -r 'join(", ")' <<<"$present")"
  jq -c --argjson p "$present" '{
    indexed_builds: ((.indexed_builds // []) | map(select(. as $n | ($p | index($n)) | not))),
    non_indexed_builds: ((.non_indexed_builds // []) + $p)
  }' "$JF_TMP/xray-builds.json" >"$JF_TMP/xray-builds.body"
  xray_put builds "$JF_TMP/xray-builds.body"
}
