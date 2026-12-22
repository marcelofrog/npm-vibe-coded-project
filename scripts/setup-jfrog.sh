#!/usr/bin/env bash
#
# Prepare JFrog for scripts/publish-build.sh. Idempotent: safe to re-run.
#
#   1. Creates the npm REMOTE repo (NPM_RESOLVE_REPO) proxying NPM_REMOTE_URL,
#      only if it does not exist yet
#   2. Creates the npm LOCAL repo (NPM_DEPLOY_REPO), only if it does not exist yet
#   3. Enables Xray for both npm repos (Artifactory "xrayIndex" flag plus
#      Xray's indexed-repositories list)
#   4. Enables Xray indexing for the build (BUILD_NAME) so build scans and the
#      build's SBOM work
#
# Existing repositories are never modified apart from switching Xray indexing
# on. What this script created or enabled is recorded in .jfrog/setup-state.json
# so that scripts/teardown-jfrog.sh only reverts that.
#
# Usage:
#   ./scripts/setup-jfrog.sh [--dry-run]
#
# Required (env or .env):
#   JF_SERVER_ID, NPM_RESOLVE_REPO, NPM_DEPLOY_REPO
# Optional:
#   NPM_REMOTE_URL   upstream registry for the remote repo
#                    (default: https://registry.npmjs.org)
#   BUILD_NAME       build to index in Xray (default: package.json name)
#   SKIP_XRAY        "true" to create repos only and skip every Xray step
#
# Needs admin (or repository-manage + Xray manage) permissions on the server.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/jfrog-common.sh
. "$SCRIPT_DIR/lib/jfrog-common.sh"

DRY_RUN=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "unknown option: $1 (try --help)" ;;
  esac
  shift
done

common_init
require_vars

log "Target: server '${JF_SERVER_ID}'"
info "resolve repo (remote): ${NPM_RESOLVE_REPO}  ->  ${NPM_REMOTE_URL}"
info "deploy repo (local):   ${NPM_DEPLOY_REPO}"
info "build for Xray:        ${BUILD_NAME}"
[ "$SKIP_XRAY" = "true" ] && info "Xray steps:            skipped (SKIP_XRAY=true)"

# --- Connectivity -----------------------------------------------------------
log "Checking connectivity"
api_call "$JF_TMP/ping.out" /artifactory/api/system/ping \
  || api_fail "cannot reach Artifactory on '${JF_SERVER_ID}'" "$JF_TMP/ping.out"
info "Artifactory: OK"
if [ "$SKIP_XRAY" != "true" ]; then
  xray_ping
  info "Xray: OK"
fi

# --- npm repositories -------------------------------------------------------
log "Ensuring npm repositories exist"
fetch_repo_list
ensure_repo "$NPM_RESOLVE_REPO" remote
ensure_repo "$NPM_DEPLOY_REPO" local

# --- Xray -------------------------------------------------------------------
if [ "$SKIP_XRAY" != "true" ]; then
  log "Enabling Xray"
  # Artifactory-side flag (only touches repos that exist but have it off).
  ensure_repo_xray_flag "$NPM_RESOLVE_REPO"
  ensure_repo_xray_flag "$NPM_DEPLOY_REPO"

  # Xray-side indexed resources: repositories, then the build.
  # Remote repos are listed by their plain key; Xray indexes the -cache itself.
  repo_entries="$(jq -nc --arg r "$NPM_RESOLVE_REPO" --arg d "$NPM_DEPLOY_REPO" '[
    {name: $r, type: "remote", pkg_type: "npm"},
    {name: $d, type: "local",  pkg_type: "npm"}
  ]')"
  xray_index_repos "$repo_entries"
  xray_index_builds "$(jq -nc --arg b "$BUILD_NAME" '[$b]')"
fi

# --- Summary ----------------------------------------------------------------
log "Done"
if [ "$DRY_RUN" = "true" ]; then
  info "dry run: nothing was changed"
else
  info "state recorded in ${STATE_FILE#"$PROJECT_DIR"/}"
  info "next: ./scripts/publish-build.sh"
fi
