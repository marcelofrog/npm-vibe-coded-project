#!/usr/bin/env bash
#
# Publish the application as a JFrog build, including all third-party
# (npm) dependencies, to JFrog Artifactory.
#
# What it does:
#   1. Binds the project to Artifactory repos (resolve + deploy) via `jf npm-config`
#   2. Resolves/installs dependencies THROUGH Artifactory (`jf npm ci|install`)
#      -> every third-party dependency is recorded in the build info
#   3. Publishes the application package itself (`jf npm publish`)
#      -> the app tarball is recorded as the build's artifact
#   4. Adds package-lock.json itself to the build (as a dependency, with its
#      checksums) and attaches environment variables to the build
#   5. Publishes the build info (`jf rt build-publish`)
#   6. (Optional) Runs an Xray build scan
#
# Required:
#   JF_SERVER_ID         JFrog CLI server id (see `jf config show`)
#   NPM_RESOLVE_REPO     Artifactory virtual/remote npm repo used for dependencies
#   NPM_DEPLOY_REPO      Artifactory local (or virtual) npm repo the app is published to
#
# Optional:
#   BUILD_NAME           default: <package.json name>
#   BUILD_NUMBER         default: <git short sha>-<UTC timestamp>, or the timestamp
#   BUILD_SCAN           "true" to run `jf build-scan` after publishing (needs Xray)
#   SKIP_PUBLISH         "true" to only collect dependencies + publish build info
#                        (use when the package version already exists in the repo)
#
# Variables can also be placed in a .env file at the project root
# (see .env.example); it is loaded automatically if present.
#
# Example:
#   JF_SERVER_ID=mysrv NPM_RESOLVE_REPO=npm-virtual NPM_DEPLOY_REPO=npm-local \
#     ./scripts/publish-build.sh
#
set -euo pipefail

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Locate project root (script lives in <root>/scripts) -------------------
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

# --- Optional .env (copy .env.example to .env) ------------------------------
# Values in .env override variables already set in the calling shell.
if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

# --- Prerequisites ----------------------------------------------------------
for tool in jf npm node jq; do
  command -v "$tool" >/dev/null 2>&1 || fail "'$tool' is required but not on PATH"
done
[ -f package.json ] || fail "package.json not found in $PROJECT_DIR"

: "${JF_SERVER_ID:?Set JF_SERVER_ID (see 'jf config show')}"
: "${NPM_RESOLVE_REPO:?Set NPM_RESOLVE_REPO (Artifactory npm repo for dependencies)}"
: "${NPM_DEPLOY_REPO:?Set NPM_DEPLOY_REPO (Artifactory npm repo to publish to)}"

jf config show "$JF_SERVER_ID" >/dev/null 2>&1 \
  || fail "JFrog CLI server '$JF_SERVER_ID' is not configured (run 'jf config show')"

# --- Build identity ---------------------------------------------------------
PKG_NAME="$(jq -r '.name' package.json)"
PKG_VERSION="$(jq -r '.version' package.json)"
TIMESTAMP="$(date -u +%Y%m%d%H%M%S)"

BUILD_NAME="${BUILD_NAME:-$PKG_NAME}"
if [ -z "${BUILD_NUMBER:-}" ]; then
  if GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null)"; then
    BUILD_NUMBER="${GIT_SHA}-${TIMESTAMP}"
  else
    BUILD_NUMBER="$TIMESTAMP"
  fi
fi

log "Build: ${BUILD_NAME} #${BUILD_NUMBER}  (package ${PKG_NAME}@${PKG_VERSION})"
echo "Server:        ${JF_SERVER_ID}"
echo "Resolve repo:  ${NPM_RESOLVE_REPO}"
echo "Deploy repo:   ${NPM_DEPLOY_REPO}"

# --- 1. Bind project to Artifactory repositories ----------------------------
# Writes .jfrog/projects/npm.yaml (project-local; does not touch ~/.npmrc).
log "Configuring npm resolve/deploy repositories"
jf npm-config \
  --global=false \
  --server-id-resolve="$JF_SERVER_ID" \
  --repo-resolve="$NPM_RESOLVE_REPO" \
  --server-id-deploy="$JF_SERVER_ID" \
  --repo-deploy="$NPM_DEPLOY_REPO"

# --- 2. Install dependencies through Artifactory (records them in the build) -
#
# The CLI records a dependency only if it can match the package's checksum in
# the resolve repo. Packages restored from node_modules or the local npm cache
# never pass through Artifactory and silently go missing from the build info
# (and therefore from the SBOM). So we start from a clean node_modules and an
# empty, throw-away npm cache to force every package to come via Artifactory.
#
# Both steps use the same module id so dependencies and the published package
# end up in ONE module of the build instead of separate ones.
MODULE_ID="${PKG_NAME}:${PKG_VERSION}"
NPM_CACHE_DIR="$(mktemp -d)"
trap 'rm -rf "$NPM_CACHE_DIR"' EXIT

log "Installing dependencies via Artifactory (clean install, fresh cache)"
rm -rf node_modules
if [ -f package-lock.json ]; then
  jf npm ci --cache="$NPM_CACHE_DIR" \
    --build-name="$BUILD_NAME" --build-number="$BUILD_NUMBER" --module="$MODULE_ID"
else
  # No lockfile yet: install creates one so future builds are reproducible.
  jf npm install --cache="$NPM_CACHE_DIR" \
    --build-name="$BUILD_NAME" --build-number="$BUILD_NUMBER" --module="$MODULE_ID"
fi

# --- 3. Publish the application package (the build's artifact) --------------
if [ "${SKIP_PUBLISH:-false}" = "true" ]; then
  log "SKIP_PUBLISH=true: not publishing the package tarball"
else
  log "Publishing ${PKG_NAME}@${PKG_VERSION} to ${NPM_DEPLOY_REPO}"
  jf npm publish \
    --build-name="$BUILD_NAME" --build-number="$BUILD_NUMBER" --module="$MODULE_ID"
fi

# --- 4. Enrich build info ---------------------------------------------------
# Record package-lock.json itself in the build (name + checksums, nothing is
# uploaded). It is added to the same module as the npm dependencies. By now
# `jf npm ci|install` has run, so the file exists and matches what was installed.
[ -f package-lock.json ] || fail "package-lock.json not found after install"
log "Adding package-lock.json to the build"
jf rt build-add-dependencies "$BUILD_NAME" "$BUILD_NUMBER" package-lock.json \
  --module="$MODULE_ID"

log "Collecting environment variables"
jf rt build-collect-env "$BUILD_NAME" "$BUILD_NUMBER"

# --- 5. Publish build info --------------------------------------------------
log "Publishing build info"
jf rt build-publish "$BUILD_NAME" "$BUILD_NUMBER" \
  --server-id="$JF_SERVER_ID"

# --- 5b. Verify package-lock.json made it into the published build info ------
# The SBOM is generated from this build info, so check it before moving on.
log "Verifying build info"
BUILD_NAME_URI="$(jq -rn --arg v "$BUILD_NAME" '$v|@uri')"
BUILD_NUMBER_URI="$(jq -rn --arg v "$BUILD_NUMBER" '$v|@uri')"
BUILD_API_PATH="/artifactory/api/build/${BUILD_NAME_URI}/${BUILD_NUMBER_URI}"

BUILD_INFO_FILE="$(mktemp)"
trap 'rm -rf "$NPM_CACHE_DIR" "$BUILD_INFO_FILE"' EXIT
jf api --server-id "$JF_SERVER_ID" "$BUILD_API_PATH" > "$BUILD_INFO_FILE" \
  || fail "could not read back build info from ${JF_SERVER_ID} (${BUILD_API_PATH})"

echo "Modules:"
jq -r '.buildInfo.modules[]? | "  \(.id): \((.artifacts // [])|length) artifact(s), \((.dependencies // [])|length) dependencies"' "$BUILD_INFO_FILE"

# (matched with endswith so a path prefix on the recorded id would not matter)
LOCKFILE_RECORDED="$(jq '[.buildInfo.modules[]? | (.dependencies // [])[] | select((.id // "") | endswith("package-lock.json"))] | length' "$BUILD_INFO_FILE")"
NPM_DEPS_RECORDED="$(jq '[.buildInfo.modules[]? | (.dependencies // [])[] | select((.id // "") | endswith("package-lock.json") | not)] | length' "$BUILD_INFO_FILE")"

[ "$LOCKFILE_RECORDED" -ge 1 ] \
  || fail "package-lock.json is not in the published build info (${BUILD_API_PATH})"
echo "package-lock.json recorded in build info: yes"
echo "npm dependencies recorded in build info:  ${NPM_DEPS_RECORDED}"
if [ "$NPM_DEPS_RECORDED" -eq 0 ]; then
  echo "note: no npm dependencies were recorded. Either the app declares none, or"
  echo "      they were not resolved through '${NPM_RESOLVE_REPO}'."
fi

# --- 6. Optional Xray scan --------------------------------------------------
if [ "${BUILD_SCAN:-false}" = "true" ]; then
  log "Scanning build with Xray"
  jf build-scan "$BUILD_NAME" "$BUILD_NUMBER" \
    --server-id="$JF_SERVER_ID"
fi

log "Done: build '${BUILD_NAME}' #${BUILD_NUMBER} published to ${JF_SERVER_ID}"
