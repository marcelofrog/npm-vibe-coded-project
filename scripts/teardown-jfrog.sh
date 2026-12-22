#!/usr/bin/env bash
#
# Undo scripts/setup-jfrog.sh.
#
# By default it only reverts what setup-jfrog.sh recorded in
# .jfrog/setup-state.json, so repositories that already existed before setup
# are never deleted:
#   - removes the build and repositories setup indexed from Xray indexing
#   - switches the Artifactory xrayIndex flag back off where setup turned it on
#   - DELETES the npm repositories that setup created (with all their contents)
#
# Usage:
#   ./scripts/teardown-jfrog.sh [--dry-run] [--yes] [--all] [--delete-builds]
#
#   --dry-run        show the plan and the calls that would be made; change nothing
#   --yes            do not ask for confirmation (required when not on a terminal)
#   --all            ignore the state file and act on the repos/build named in
#                    .env (NPM_RESOLVE_REPO, NPM_DEPLOY_REPO, BUILD_NAME), even if
#                    they existed before setup. DESTRUCTIVE for pre-existing repos.
#   --delete-builds  also delete every published run of BUILD_NAME from
#                    Artifactory's build-info (artifacts are left in place)
#
# Required (env or .env): JF_SERVER_ID. With --all also NPM_RESOLVE_REPO,
# NPM_DEPLOY_REPO. SKIP_XRAY=true skips the Xray steps.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/jfrog-common.sh
. "$SCRIPT_DIR/lib/jfrog-common.sh"

DRY_RUN=false
ASSUME_YES=false
ACT_ON_ALL=false
DELETE_BUILDS=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)       DRY_RUN=true ;;
    --yes|-y)        ASSUME_YES=true ;;
    --all)           ACT_ON_ALL=true ;;
    --delete-builds) DELETE_BUILDS=true ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "unknown option: $1 (try --help)" ;;
  esac
  shift
done

common_init
[ "$ACT_ON_ALL" = "true" ] && require_vars

# --- Work out what to act on ------------------------------------------------
STATE_OK=false
if [ -f "$STATE_FILE" ]; then
  STATE_OK=true
  state_server="$(jq -r '.serverId // empty' "$STATE_FILE")"
  [ -z "$state_server" ] || [ "$state_server" = "$JF_SERVER_ID" ] \
    || fail "state file was written for server '$state_server', but JF_SERVER_ID is '$JF_SERVER_ID'"
fi

if [ "$ACT_ON_ALL" = "true" ]; then
  # Explicit: everything named in the configuration.
  REPOS_JSON="$(jq -nc --arg r "$NPM_RESOLVE_REPO" --arg d "$NPM_DEPLOY_REPO" \
    '[{key: $r, rclass: "remote"}, {key: $d, rclass: "local"}]')"
  XRAY_REPOS_JSON="$(jq -nc --arg r "$NPM_RESOLVE_REPO" --arg d "$NPM_DEPLOY_REPO" '[
    {name: $r, type: "remote", pkg_type: "npm"}, {name: $d, type: "local", pkg_type: "npm"}]')"
  XRAY_BUILDS_JSON="$(jq -nc --arg b "$BUILD_NAME" '[$b]')"
  FLAG_REPOS_JSON='[]'
else
  if [ "$STATE_OK" != "true" ]; then
    log "Nothing to do"
    info "no ${STATE_FILE#"$PROJECT_DIR"/} found, so setup-jfrog.sh has not recorded anything to undo."
    info "Re-run with --all to act on the repositories and build named in .env."
    exit 0
  fi
  REPOS_JSON="$(jq -c '.createdRepos // []' "$STATE_FILE")"
  XRAY_REPOS_JSON="$(jq -c '.xrayIndexedRepos // []' "$STATE_FILE")"
  XRAY_BUILDS_JSON="$(jq -c '.xrayIndexedBuilds // []' "$STATE_FILE")"
  FLAG_REPOS_JSON="$(jq -c '.xrayFlagEnabled // []' "$STATE_FILE")"
fi

if [ "$SKIP_XRAY" = "true" ]; then
  XRAY_REPOS_JSON='[]'
  XRAY_BUILDS_JSON='[]'
  FLAG_REPOS_JSON='[]'
fi

# Only delete repos that are actually there.
fetch_repo_list
DELETE_KEYS="$(jq -c --slurpfile all "$JF_TMP/repos.json" \
  '[.[] | .key as $k | select(($all[0] | map(.key) | index($k)) != null) | .key]' <<<"$REPOS_JSON")"
# Flag reverts only for repos that still exist and are not being deleted anyway.
REVERT_KEYS="$(jq -c --argjson del "$DELETE_KEYS" --slurpfile all "$JF_TMP/repos.json" \
  '[.[] | select(. as $k | ($del | index($k)) == null and (($all[0] | map(.key) | index($k)) != null))]' <<<"$FLAG_REPOS_JSON")"

# --- Plan -------------------------------------------------------------------
log "Teardown plan for server '${JF_SERVER_ID}'$([ "$ACT_ON_ALL" = "true" ] && echo ' (--all: ignoring state file)')"
info "Xray: stop indexing repositories: $(jq -r 'if length == 0 then "(none)" else map(.name) | join(", ") end' <<<"$XRAY_REPOS_JSON")"
info "Xray: stop indexing builds:       $(jq -r 'if length == 0 then "(none)" else join(", ") end' <<<"$XRAY_BUILDS_JSON")"
info "Artifactory: switch xrayIndex off: $(jq -r 'if length == 0 then "(none)" else join(", ") end' <<<"$REVERT_KEYS")"
info "Artifactory: DELETE repositories: $(jq -r 'if length == 0 then "(none)" else join(", ") end' <<<"$DELETE_KEYS")"
[ "$DELETE_BUILDS" = "true" ] && info "Artifactory: DELETE all runs of build '${BUILD_NAME}'"

if [ "$DELETE_KEYS" = "[]" ] && [ "$XRAY_REPOS_JSON" = "[]" ] && [ "$XRAY_BUILDS_JSON" = "[]" ] \
   && [ "$REVERT_KEYS" = "[]" ] && [ "$DELETE_BUILDS" != "true" ]; then
  log "Nothing to do (everything is already gone)"
  [ "$DRY_RUN" = "true" ] || rm -f "$STATE_FILE"
  exit 0
fi

if [ "$DELETE_KEYS" != "[]" ]; then
  warn "deleting a repository permanently removes every artifact stored in it"
fi

if [ "$DRY_RUN" != "true" ] && [ "$ASSUME_YES" != "true" ]; then
  [ -t 0 ] || fail "not running on a terminal; re-run with --yes to confirm"
  printf '\nType "yes" to continue: '
  read -r answer
  [ "$answer" = "yes" ] || fail "aborted"
fi

# --- Execute ----------------------------------------------------------------
if [ "$XRAY_BUILDS_JSON" != "[]" ] || [ "$XRAY_REPOS_JSON" != "[]" ]; then
  log "Updating Xray indexing"
  xray_ping
  [ "$XRAY_BUILDS_JSON" = "[]" ] || xray_unindex_builds "$XRAY_BUILDS_JSON"
  [ "$XRAY_REPOS_JSON" = "[]" ]  || xray_unindex_repos "$XRAY_REPOS_JSON"
fi

if [ "$REVERT_KEYS" != "[]" ]; then
  log "Reverting Artifactory xrayIndex flags"
  for key in $(jq -r '.[]' <<<"$REVERT_KEYS"); do
    set_repo_xray_flag_off "$key"
  done
fi

if [ "$DELETE_BUILDS" = "true" ]; then
  log "Deleting published builds of '${BUILD_NAME}'"
  jq -nc --arg b "$BUILD_NAME" '{buildName: $b, deleteAll: true, deleteArtifacts: false}' >"$JF_TMP/build-delete.json"
  api_mutate "$JF_TMP/build-delete.out" /artifactory/api/build/delete \
    -X POST -H "Content-Type: application/json" --input "$JF_TMP/build-delete.json" \
    || warn "could not delete builds of '${BUILD_NAME}' (none published, or no permission)"
fi

if [ "$DELETE_KEYS" != "[]" ]; then
  log "Deleting repositories"
  for key in $(jq -r '.[]' <<<"$DELETE_KEYS"); do
    delete_repo "$key"
  done
fi

log "Done"
if [ "$DRY_RUN" = "true" ]; then
  info "dry run: nothing was changed"
else
  rm -f "$STATE_FILE"
  info "removed ${STATE_FILE#"$PROJECT_DIR"/}"
fi
