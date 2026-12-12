#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Named @build / @end comment pairs are extension points for project generators.
# Staged build/release script. Keep the stage names and order; delete stages the project does not need.
set -euo pipefail

# @build project
# ── Project identity ──────────────────────────────────────────────────────────
REPO_NAME="myapp"
GITHUB_USER="superkeyor"
# --private | --public | --local. Local keeps the git/GitHub code below but skips it at runtime;
# to go online later change this line (or run REPO_VISIBILITY=--private ./build.sh once).
REPO_VISIBILITY="${REPO_VISIBILITY---local}"
DEPLOY_DIR="${MYAPP_DEPLOY-$HOME/Dropbox/Apps/KeyboardMaestro}"   # empty = skip deploy
VERSION_FILE=""   # e.g. pyproject.toml; empty = the latest git tag is the only record

# ── Switches (true/false; environment overrides; --skip/--only override both) ─
RUN_TEST="${RUN_TEST-true}"           # format, lint, tests
RUN_BUILD="${RUN_BUILD-true}"         # artifacts into dist/
RUN_SIGN="${RUN_SIGN-true}"           # only if the artifact needs signing (else delete the stage)
RUN_DEPLOY="${RUN_DEPLOY-true}"       # copy the result to its installed location
RUN_COMMIT="${RUN_COMMIT-true}"       # git add -A + commit (after the build succeeded)
RUN_TAG="${RUN_TAG-true}"             # v<version>
RUN_PUSH="${RUN_PUSH-true}"           # create the GitHub repo if missing, push commits and tags
RUN_RELEASE="${RUN_RELEASE-true}"     # GitHub release with dist/ files
RUN_PUBLISH="${RUN_PUBLISH-true}"     # PyPI, Docker Hub, ... (irreversible: keep last)
# ──────────────────────────────────────────────────────────────────────────────

STAGES=(test build sign deploy commit tag push release publish)
REPO_URL="git@github.com:$GITHUB_USER/$REPO_NAME.git"
# @end project

# @build help
usage() {
    cat <<'HELP'
build.sh - test, build, sign, deploy, commit, tag, push, release and publish this project.

Usage:
    ./build.sh [options]
    --only STAGE      run just this stage (repeatable)
    --skip STAGE      skip this stage (repeatable)
    --version X.Y.Z   release this version instead of the next one
    --bump PART       major, minor or patch instead of the automatic rule
    -m, --message M   commit message (default: "release <version>")
    -n, --dry-run     print what each stage would do; change nothing
    -h, --help        show this help

Notes:
    1. Stages run in this order: test, build, sign, deploy, commit, tag, push, release, publish. All are on by default (switches at the top of the script), so a plain ./build.sh really commits, tags, pushes and releases: try -n first.
    2. The version is decided before any stage: --version, else the version file or latest tag, bumped by one patch (patch 9 rolls to the next minor: 0.1.9 -> 0.2.0; minor 9 and patch 9 to the next major). A version already ahead of the latest tag is reused, and nothing is bumped when HEAD is tagged and clean.
    3. Commit comes after build, sign and deploy, so only a state that built is committed. Irreversible stages come last.
    4. REPO_VISIBILITY=--local skips push and release; --private or --public creates the GitHub repo on the first push.
    5. Every stage skips work that is already done, so a failed run can simply be repeated.

Example:
    ./build.sh -n
    ./build.sh --skip deploy -m "Fix capture"
HELP
}
# @end help

# ── Args ──────────────────────────────────────────────────────────────────────
MSG="" DRY=0 ONLY=() SKIP=() BUMP=auto
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -n|--dry-run) DRY=1; shift ;;
        -m|--message) MSG="${2:?-m needs a message}"; shift 2 ;;
        --only) ONLY+=("${2:?--only needs a stage}"); shift 2 ;;
        --skip) SKIP+=("${2:?--skip needs a stage}"); shift 2 ;;
        --version) VERSION="${2:?--version needs X.Y.Z}"; shift 2 ;;
        --bump) BUMP="${2:?--bump needs major, minor or patch}"; shift 2 ;;
        *) echo "build.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
case "$BUMP" in auto|major|minor|patch) ;; *) echo "build.sh: --bump must be major, minor or patch" >&2; exit 2 ;; esac
case "$REPO_VISIBILITY" in --private|--public|--local) ;; *) echo "build.sh: REPO_VISIBILITY must be --private, --public or --local" >&2; exit 2 ;; esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"

# ── Runner ────────────────────────────────────────────────────────────────────
in_list() { local x="$1"; shift; local i; for i in "$@"; do [[ "$i" == "$x" ]] && return 0; done; return 1; }

# On failure, give the stage loop the reason it was skipped.
enabled() {
    local stage="$1" var
    in_list "$stage" "${STAGES[@]}" || return 1
    if [[ ${#ONLY[@]} -gt 0 ]]; then
        in_list "$stage" "${ONLY[@]}" && return 0
        stage_skip_reason="excluded by --only"
        return 1
    fi
    if [[ ${#SKIP[@]} -gt 0 ]] && in_list "$stage" "${SKIP[@]}"; then
        stage_skip_reason="--skip $stage"
        return 1
    fi
    var="RUN_$(printf '%s' "$stage" | tr '[:lower:]' '[:upper:]')"
    [[ "${!var-false}" == true ]] && return 0
    stage_skip_reason="$var=${!var-false}"
    return 1
}

# Run a command, or only print it in a dry run.
run() {
    if [[ $DRY == 1 ]]; then
        if [[ "$1" == gh_ ]]; then shift; set -- gh "$@"; fi
        printf '   would run: %s\n' "$*"
    else "$@"; fi
}

gh_() { ep run github -- gh "$@"; }
local_mode() { [[ "$REPO_VISIBILITY" == --local ]]; }

# ── Version ───────────────────────────────────────────────────────────────────
# Single-digit minor and patch: x.y.9 -> x.(y+1).0 and x.9.9 -> (x+1).0.0.
next_version() {
    local major minor patch
    IFS=. read -r major minor patch <<<"$1"
    case "$BUMP" in
        major) echo "$((major + 1)).0.0" ;;
        minor) echo "$major.$((minor + 1)).0" ;;
        patch) echo "$major.$minor.$((patch + 1))" ;;
        *)
            if ((patch < 9)); then echo "$major.$minor.$((patch + 1))"
            elif ((minor < 9)); then echo "$major.$((minor + 1)).0"
            else echo "$((major + 1)).0.0"; fi ;;
    esac
}

# Adapt both functions to the project's version file (default: pyproject.toml).
read_file_version() { sed -n 's/^version = "\(.*\)"$/\1/p' "$VERSION_FILE" | head -n 1; }
write_file_version() { sed -i.bak "s/^version = \".*\"$/version = \"$1\"/" "$VERSION_FILE" && rm -f "$VERSION_FILE.bak"; }

# @build version
resolve_version() {
    local tag file=""
    tag="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
    tag="${tag#v}"
    [[ -z "$VERSION_FILE" ]] || file="$(read_file_version)"
    if [[ -n "${VERSION:-}" ]]; then
        :
    elif [[ -n "$tag" && -z "$(git status --porcelain)" ]] && git describe --exact-match --tags --match 'v[0-9]*' HEAD >/dev/null 2>&1; then
        VERSION="$tag"   # already released and nothing changed since
    elif [[ -n "$file" && "$file" != "$tag" ]]; then
        VERSION="$file"  # unreleased version already in the file (first release, or an earlier run that stopped)
    elif [[ -n "${file:-$tag}" ]]; then
        VERSION="$(next_version "${file:-$tag}")"
    else
        VERSION="0.1.0"
    fi
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "build.sh: bad version: $VERSION" >&2; exit 2; }
}
# @end version

# Called by the build stage: the version file must carry the version that is built and committed.
stamp_version() {
    [[ -n "$VERSION_FILE" && "$(read_file_version)" != "$VERSION" ]] || return 0
    run write_file_version "$VERSION"
}

# ── Preflight ─────────────────────────────────────────────────────────────────
# @build preflight
preflight() {
    local_mode && return 0
    enabled push || enabled release || enabled publish || return 0
    [[ "$(git branch --show-current)" == main ]] || { echo "build.sh: not on main" >&2; exit 1; }
    # The repo may not exist yet (the push stage creates it): then there is nothing to compare.
    if git fetch --quiet "$REPO_URL" main 2>/dev/null; then
        git merge-base --is-ancestor FETCH_HEAD HEAD || { echo "build.sh: $REPO_NAME has commits not here; pull first" >&2; exit 1; }
    fi
}
# @end preflight

# ── Stages ────────────────────────────────────────────────────────────────────
# @build step_test
step_test() {
    [[ -x scripts/check.sh ]] || { echo "   no scripts/check.sh"; return 0; }
    run scripts/check.sh
}
# @end step_test

# @build step_build
step_build() {
    stamp_version
    run rm -rf dist
    run mkdir -p dist
    # run go build -trimpath -ldflags "-X main.version=$VERSION" -o "dist/$REPO_NAME" ./cmd/$REPO_NAME
    # (cd dist && shasum -a 256 * > SHA256SUMS)
}
# @end step_build

# @build step_sign
step_sign() {
    : # e.g. codesign --force --sign "$IDENTITY" "dist/$REPO_NAME"
}
# @end step_sign

# @build step_deploy
step_deploy() {
    [[ -n "$DEPLOY_DIR" ]] || { echo "   deploy disabled (empty deploy dir)"; return 0; }
    [[ -f "dist/$REPO_NAME" ]] || { echo "   nothing built to deploy"; return 0; }
    if cmp -s "dist/$REPO_NAME" "$DEPLOY_DIR/$REPO_NAME" 2>/dev/null; then echo "   already deployed"; return 0; fi
    # Stop a running instance first, and restart and check it after.
    run rm -f "$DEPLOY_DIR/$REPO_NAME"
    run cp "dist/$REPO_NAME" "$DEPLOY_DIR/$REPO_NAME"
}
# @end step_deploy

# @build step_commit
step_commit() {
    if [[ -z "$(git status --porcelain)" ]]; then echo "   nothing to commit"; return 0; fi
    git status --short
    run git add -A
    run git commit -q -m "${MSG:-release $VERSION}"
}
# @end step_commit

# @build step_tag
step_tag() {
    if git describe --exact-match --tags --match 'v[0-9]*' HEAD >/dev/null 2>&1; then echo "   HEAD already tagged"; return 0; fi
    run git tag "v$VERSION"
}
# @end step_tag

# @build step_push
step_push() {
    local_mode && { echo "   local mode: skipping push (no remote)"; return 0; }
    if ! gh_ repo view "$GITHUB_USER/$REPO_NAME" >/dev/null 2>&1; then
        run gh_ repo create "$GITHUB_USER/$REPO_NAME" "$REPO_VISIBILITY"
    fi
    git remote get-url origin >/dev/null 2>&1 || run git remote add origin "$REPO_URL"
    run git push "$REPO_URL" main --tags
}
# @end step_push

# @build step_release
step_release() {
    local_mode && { echo "   local mode: skipping release"; return 0; }
    if gh_ release view "v$VERSION" --repo "$GITHUB_USER/$REPO_NAME" >/dev/null 2>&1; then echo "   v$VERSION already released"; return 0; fi
    run gh_ release create "v$VERSION" dist/* --repo "$GITHUB_USER/$REPO_NAME" --generate-notes
}
# @end step_release

# @build step_publish
step_publish() {
    : # e.g. uv publish (irreversible: keep last; check for an existing upload first)
}
# @end step_publish

# @build helpers
# @end helpers

# ── Main ──────────────────────────────────────────────────────────────────────
for s in ${ONLY[@]+"${ONLY[@]}"} ${SKIP[@]+"${SKIP[@]}"}; do
    in_list "$s" "${STAGES[@]}" || { echo "build.sh: unknown stage: $s" >&2; exit 2; }
done
resolve_version
preflight
# @build prepare
# @end prepare
for stage in "${STAGES[@]}"; do
    if enabled "$stage"; then
        printf '== %s (%s)\n' "$stage" "$VERSION"
        "step_$stage"
    else
        printf '== %s (skipped: %s)\n' "$stage" "$stage_skip_reason"
    fi
done
local_mode || printf '\nVisit https://github.com/%s/%s\n' "$GITHUB_USER" "$REPO_NAME"
