# NPM vibe coded project: published as a JFrog build

A sample npm app, plus a set of scripts that

1. prepare JFrog (npm repositories, Xray indexing),
2. build the app with **all npm dependencies resolved through Artifactory**, and
3. publish the result as a **JFrog build** (build info with dependencies, the
   package, `package-lock.json`, environment) that Xray can scan and turn into an SBOM.

```
npm-vibe-coded-project/
├── server.js, public/        the app (sample: Express serving a static UI)
├── package.json, package-lock.json
├── .env.example              copy to .env and fill in (never commit .env)
└── scripts/
    ├── setup-jfrog.sh        create npm repos + enable Xray (idempotent)
    ├── publish-build.sh      install via Artifactory, publish package + build info
    ├── teardown-jfrog.sh     undo what setup created
    └── lib/jfrog-common.sh   helpers shared by setup/teardown
```

Contents: [1. Environment and prerequisites](#1-environment-and-prerequisites) ·
[2. `.env` configuration and setup flow](#2-env-configuration-and-setup-flow) ·
[3. Running the sample](#3-running-the-sample) ·
[4. Adapting this to a different npm app](#4-adapting-this-to-a-different-npm-app) ·
[Troubleshooting](#troubleshooting)

---

## 1. Environment and prerequisites

### Tools

| Tool | Needed for | Notes |
|---|---|---|
| Node.js 18+ and npm | the app, `npm ci` | Express 5 requires Node 18 or newer |
| JFrog CLI (`jf`) 2.x | everything JFrog | developed against 2.133.0 |
| `jq` | all scripts | JSON handling |
| bash 3.2+ | all scripts | the macOS default works |

Install the JFrog CLI:

```bash
brew install jfrog-cli                         # macOS / Linuxbrew
# or
curl -fL https://install-cli.jfrog.io | sh     # any Unix-like system
jf --version
```

### JFrog platform

- A JFrog Platform instance with **Artifactory**. **Xray** is needed for
  indexing, build scans and SBOMs (you can skip it with `SKIP_XRAY=true`).
- Permissions for the identity you configure in the CLI:

| Task | Permissions needed |
|---|---|
| `setup-jfrog.sh` / `teardown-jfrog.sh` | admin, or "manage repositories" plus Xray manage |
| `publish-build.sh` | read on the resolve repo, deploy on the deploy repo, permission to create builds (build-info) |
| `BUILD_SCAN=true` | Xray view/scan rights |

### Configure the JFrog CLI

The CLI stores one or more *servers* under `~/.jfrog/`. Each has a **server id**,
and that id is what you put in `.env` as `JF_SERVER_ID`. Create one with either:

```bash
# Option A: browser login (workstations)
jf login

# Option B: non-interactive, with an access token
printf '%s' "$MY_ACCESS_TOKEN" | jf config add my-server \
  --url=https://<your-host>.jfrog.io \
  --access-token-stdin --interactive=false
```

Verify it:

```bash
jf config show                       # lists every configured server and its id
jf rt ping --server-id=my-server     # prints OK when Artifactory is reachable
```

If you have several servers configured, nothing in this project picks one for
you: the scripts only ever talk to the server named in `JF_SERVER_ID`.

---

## 2. `.env` configuration and setup flow

```bash
cp .env.example .env      # then edit .env
```

`.env` is in `.gitignore`. It holds **no secrets**: credentials stay in the
JFrog CLI configuration.

### Variables

| Variable | Required | Default | Used by | Meaning |
|---|---|---|---|---|
| `JF_SERVER_ID` | yes | none | all | CLI server id (`jf config show`) |
| `NPM_RESOLVE_REPO` | yes | none | all | Artifactory npm repo dependencies are downloaded from (a remote repo proxying npmjs.org, or a virtual repo) |
| `NPM_DEPLOY_REPO` | yes | none | all | Artifactory npm **local** repo the app package is published to |
| `BUILD_NAME` | no | `name` in `package.json` | all | Build name in Artifactory; Xray indexing is keyed on it |
| `BUILD_NUMBER` | no | `<git sha>-<UTC timestamp>` (just the timestamp if the repo has no commits) | publish | Must be unique per run |
| `BUILD_SCAN` | no | `false` | publish | `true` runs an Xray build scan after publishing |
| `SKIP_PUBLISH` | no | `false` | publish | `true` records dependencies and build info but does not upload the package (use when that version already exists) |
| `NPM_REMOTE_URL` | no | `https://registry.npmjs.org` | setup | Upstream for the remote repo, if setup has to create it |
| `SKIP_XRAY` | no | `false` | setup, teardown | `true` skips every Xray step |

> **`.env` wins.** Values in `.env` override variables you set in your shell.
> To set a variable from the command line or a CI system, remove it from `.env`
> or don't create a `.env` there.

### How the pieces fit

```
 .env ──────────────┬───────────────────────────┬───────────────────────────┐
                    ▼                           ▼                           ▼
        scripts/setup-jfrog.sh      scripts/publish-build.sh     scripts/teardown-jfrog.sh
        (once per environment)      (every build)                (when you are done)
                    │                           │                           │
   creates npm repos if missing     jf npm-config (bind repos)    reverts only what setup
   turns Xray on for the repos      jf npm ci  (via Artifactory)  recorded in
   indexes BUILD_NAME in Xray       jf npm publish                .jfrog/setup-state.json
   writes .jfrog/setup-state.json   adds package-lock.json
                                    build-publish + verify
                                    [optional Xray scan]
```

### `setup-jfrog.sh` in detail

```bash
./scripts/setup-jfrog.sh --dry-run    # read-only: shows exactly what it would do
./scripts/setup-jfrog.sh              # does it
```

1. Checks that Artifactory (and Xray) are reachable on `JF_SERVER_ID`.
2. Creates `NPM_RESOLVE_REPO` as an npm **remote** repo and `NPM_DEPLOY_REPO` as an
   npm **local** repo, **only if they do not exist**. Existing repos are left
   untouched, except that Xray indexing is switched on if it was off.
3. Enables Xray for both repos (Artifactory `xrayIndex` flag, plus Xray's indexed-repositories list).
4. Indexes `BUILD_NAME` in Xray, which is what lets Xray scan the build and produce its SBOM.
   (The build-info repository itself has no Xray switch; Xray indexes builds by name.)
5. Records what it created in `.jfrog/setup-state.json`. It is safe to re-run.

On a shared Xray, the scripts send the full merged indexed lists, so other
teams' indexed repos and builds are preserved.

### `teardown-jfrog.sh`

```bash
./scripts/teardown-jfrog.sh --dry-run          # show the plan
./scripts/teardown-jfrog.sh                    # asks you to type "yes"
./scripts/teardown-jfrog.sh --delete-builds    # also delete published runs of BUILD_NAME
./scripts/teardown-jfrog.sh --all              # act on what .env names, even pre-existing repos
```

By default it only removes what setup created or enabled. **Deleting a
repository permanently deletes everything stored in it**, and `--all` will do that
to repos that existed before setup.

---

## 3. Running the sample

```bash
# 0. prerequisites from section 1 are installed and `jf config show` lists your server
cd npm-vibe-coded-project

# 1. configure
cp .env.example .env
$EDITOR .env            # set JF_SERVER_ID, NPM_RESOLVE_REPO, NPM_DEPLOY_REPO

# 2. prepare JFrog (skip if the repos already exist and Xray indexes them)
./scripts/setup-jfrog.sh --dry-run
./scripts/setup-jfrog.sh

# 3. build and publish
./scripts/publish-build.sh
```

### What `publish-build.sh` does

| Step | Command | Result in the build |
|---|---|---|
| 1 | `jf npm-config` | binds this project to your resolve and deploy repos (writes `.jfrog/projects/npm.yaml`, not `~/.npmrc`) |
| 2 | `jf npm ci --cache=<empty temp dir>` after `rm -rf node_modules` | every npm dependency is downloaded **through Artifactory** and recorded as a build dependency |
| 3 | `jf npm publish` | the package tarball is uploaded and recorded as the build artifact |
| 4 | `jf rt build-add-dependencies ... package-lock.json` | the lockfile itself (checksums) is added to the build; environment variables are collected |
| 5 | `jf rt build-publish` | build info is published |
| 5b | reads the build info back | fails if `package-lock.json` is missing from it; reports how many npm dependencies were recorded |
| 6 | `jf build-scan` (only if `BUILD_SCAN=true`) | Xray scan of the build |

Why the clean install: the CLI only records a dependency it can match in the
resolve repo. Packages restored from `node_modules` or the local npm cache never
pass through Artifactory and would silently be missing from the build info and
the SBOM.

### Check the result

- Artifactory UI: **Builds** → `<build-name>` → the build number → *Published
  Modules* (the module `<package-name>:<version>`: one artifact, the npm dependencies
  and `package-lock.json` as dependencies).
- Xray: scan results and the SBOM for that build. If nothing shows up, check that
  the build is indexed (**Administration → Xray Settings → Indexed Resources →
  Builds**), or re-run `setup-jfrog.sh`.
- From the CLI:
  ```bash
  jf api --server-id <id> "/artifactory/api/build/<build-name>/<build-number>" | jq '.buildInfo.modules[] | {id, deps: (.dependencies|length)}'
  ```

### Publishing again

- **Package versions are immutable.** Publishing `1.1.0` twice fails. Bump first:
  `npm version patch --no-git-tag-version` (or use `SKIP_PUBLISH=true`).
- **Build numbers must be unique.** Leave `BUILD_NUMBER` unset to get a fresh one
  each run, or set it yourself.

### Running the app locally

```bash
npm start        # http://localhost:3000   (PORT=... to change it)
```

The lockfile records Artifactory URLs (see section 4), so install dependencies
through the JFrog CLI, which supplies the credentials:

```bash
jf npm ci        # uses .jfrog/projects/npm.yaml, written by the first publish run
```

The sample declares `express`, `body-parser`, `cors`, `dotenv` and `axios`;
the current `server.js` only uses `express`. The rest are there to give the
build a realistic dependency tree.

---

## 4. Adapting this to a different npm app

The scripts are not specific to this project. They read the app's identity from
its `package.json`.

### Checklist

1. **Copy** `scripts/` and `.env.example` into the other project's root (the
   scripts find the project root as the parent of `scripts/`). Copy the relevant
   `.gitignore` lines too (`.env`, `.jfrog/setup-state.json`, `.jfrog/projects/*`, `node_modules/`).
2. **`package.json` must have** a `name` and a `version`, must **not** be
   `"private": true`, and should declare a `files` array (or have an `.npmignore`) so
   the tarball only contains what you want to ship.
3. **Commit a `package-lock.json`** (the script uses `npm ci`). If there is none,
   the script falls back to `npm install` and creates one.
4. **Create `.env`** from `.env.example`:
   - `JF_SERVER_ID`: the server to use.
   - `NPM_RESOLVE_REPO` / `NPM_DEPLOY_REPO`: any npm repos you can use. Setup can create them.
   - `BUILD_NAME`: give each app its own name. It defaults to the package name.
5. **Run** `./scripts/setup-jfrog.sh --dry-run`, then without `--dry-run`, then `./scripts/publish-build.sh`.

### Things that change per app

| Situation | What to do |
|---|---|
| App is not meant to be published (`"private": true`, or a deployable service) | Set `SKIP_PUBLISH=true`. The build still records dependencies, the lockfile and environment, but has no package artifact. |
| Different server or repos than the lockfile was generated with | The lockfile stores the full download URL of every package (here `solenglatest.jfrog.io`). Regenerate it against the new repos: `rm package-lock.json && jf npm install`. Otherwise `npm ci` keeps downloading from the old server. |
| Scoped name (`@scope/name`) | Not tested here. Run one publish against a test repo and check the result before relying on it. |
| Monorepo / npm workspaces | Run the scripts once per package directory, each with its own `BUILD_NAME`. Not tested here. |
| Yarn or pnpm | Not supported: the scripts call `jf npm`. |
| CI instead of a laptop | Provide the variables from the CI system and do not ship a `.env` (it would override them). Use `BUILD_NUMBER=$CI_BUILD_NUMBER`. Configure the CLI with `jf config add ... --access-token-stdin --interactive=false` in the job. |
| JFrog Projects | These scripts don't pass `--project`; builds go to the platform-level build-info repo. |

### Things that stay the same

- The flow: configure repos, install through Artifactory, add the package and
  lockfile, publish build info, verify.
- `BUILD_NAME` links publishing and Xray indexing, so keep it identical for
  `setup-jfrog.sh` and `publish-build.sh`.

---

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `server '<id>' is not configured` | `JF_SERVER_ID` doesn't match any id in `jf config show`. |
| 401 / 403 from the CLI | Token expired or lacks permissions (see the table in section 1). Re-run `jf login` or `jf config add --overwrite` for the **same** server id. |
| 403 or 409 on publish | That package version is already in the deploy repo. Bump the version or set `SKIP_PUBLISH=true`. |
| Build has 0 npm dependencies | The app declares none, or the packages did not come through `NPM_RESOLVE_REPO` (the script prints a note). |
| `package-lock.json is not in the published build info` | The `build-add-dependencies` step failed or the recorded id differs. Print the build's `dependencies` (command in section 3) and compare. |
| `npm ci` fails with "package.json and package-lock.json are not in sync" | Run `jf npm install` to refresh the lockfile and commit it. |
| `npm ci` downloads from the wrong server or gets 401 | The lockfile points at a different Artifactory. See "Different server or repos" above. |
| Xray shows nothing for the build | The build name isn't indexed. Re-run `setup-jfrog.sh`, and wait a few minutes after publishing. |
| Setup: "Xray is not reachable" | Xray isn't enabled or reachable for that user. Fix it, or set `SKIP_XRAY=true`. |
