#!/bin/bash
# Releases a new version of TrueTone Manager.
#
#   scripts/release.sh 1.2.0               a version number
#   scripts/release.sh patch|minor|major   the next one after the last tag
#   scripts/release.sh minor --notes FILE  notes from a file instead of the editor
#   scripts/release.sh minor --dry-run     run the checks and show the notes, change nothing
#
# Checks that main is clean and matches GitHub, drafts release notes from the commits since the
# last release and opens them in $VISUAL or $EDITOR (nano if neither is set), and runs the tests.
# Then it tags main and pushes the tag, waits for the release workflow, and checks that the release, the appcast and
# the Homebrew cask all have the new version.
set -euo pipefail

# MARK: This app

APP_NAME="TrueTone Manager"
REPO="martinrusetski/true-tone-manager"
TAP="martinrusetski/homebrew-tap"
CASK="true-tone-manager"
# The file that holds the version, or empty when the tag alone sets it.
VERSION_FILE=""
# Whether the workflow reads the notes from the tag's body, under a "Release vX.Y.Z" subject line,
# or takes the whole tag message as the notes.
TAG_SUBJECT=true
dmg_name() { echo "TrueToneManager-$1.dmg"; }
run_tests() { swift test; }

# The rest is the same in every app's copy of this script.

START_DIR="$PWD"
cd "$(dirname "$0")/.."

fail() { echo "release: $*" >&2; exit 1; }

# MARK: Arguments

TARGET=""
NOTES_FILE=""
DRY_RUN=false
while [ $# -gt 0 ]; do
    case "$1" in
        --notes)
            NOTES_FILE="${2:?--notes needs a file}"
            case "$NOTES_FILE" in /*) ;; *) NOTES_FILE="$START_DIR/$NOTES_FILE" ;; esac
            [ -f "$NOTES_FILE" ] || fail "no file at $NOTES_FILE"
            shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        -*) fail "unknown option $1" ;;
        *) [ -z "$TARGET" ] || fail "give one version"; TARGET="$1"; shift ;;
    esac
done
[ -n "$TARGET" ] || fail "give a version, such as 1.2.0, or patch, minor or major"

git fetch --quiet --tags origin main
LAST_TAG="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
if [ -n "$VERSION_FILE" ]; then
    CURRENT="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    [ -n "$LAST_TAG" ] || fail "no v* tag to count from. Give the version"
    CURRENT="${LAST_TAG#v}"
fi
IFS=. read -r MAJOR MINOR PATCH <<< "$CURRENT"
case "$TARGET" in
    patch) NEW="$MAJOR.$MINOR.$((PATCH + 1))" ;;
    minor) NEW="$MAJOR.$((MINOR + 1)).0" ;;
    major) NEW="$((MAJOR + 1)).0.0" ;;
    *) NEW="${TARGET#v}" ;;
esac
TAG="v$NEW"
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$NEW isn't a version such as 1.2.0"
[ "$NEW" != "$CURRENT" ] && [ "$(printf '%s\n%s\n' "$CURRENT" "$NEW" | sort -V | tail -1)" = "$NEW" ] \
    || fail "$NEW isn't newer than $CURRENT"

# MARK: Checks

command -v gh > /dev/null || fail "needs the GitHub CLI (gh)"
gh auth status > /dev/null 2>&1 || fail "gh isn't signed in"
[ "$(git branch --show-current)" = main ] || fail "switch to main first"
[ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
    || fail "main differs from GitHub's main. Pull or push first"
git rev-parse --quiet --verify "refs/tags/$TAG" > /dev/null && fail "$TAG already exists"

RANGE="${LAST_TAG:+$LAST_TAG..}HEAD"
CHANGES="$(git log --no-merges --format='- %s' "$RANGE" | grep -v -e '^- Update appcast for ' -e '^- Release v\{0,1\}[0-9]' || true)"
[ -n "$CHANGES" ] || fail "nothing has changed since $LAST_TAG"

echo "Releasing $APP_NAME $NEW (now $CURRENT), with $(printf '%s\n' "$CHANGES" | wc -l | tr -d ' ') commit(s) since ${LAST_TAG:-the start}."

# MARK: Release notes

DRAFT="$(mktemp -t release-notes)"
trap 'rm -f "$DRAFT" "$DRAFT.log"' EXIT
if [ -n "$NOTES_FILE" ]; then
    cp "$NOTES_FILE" "$DRAFT"
else
    {
        echo "# Release notes for $APP_NAME $NEW. They show on GitHub and in the update window."
        echo "# Rewrite the commits below as changes a user would notice. Lines starting"
        echo "# with # are dropped. Save an empty file to stop."
        echo
        printf '%s\n' "$CHANGES"
    } > "$DRAFT"
    if $DRY_RUN; then
        :
    elif [ -t 0 ] && [ -t 1 ]; then
        ${VISUAL:-${EDITOR:-nano}} "$DRAFT"
    else
        fail "no terminal to edit the notes in. Write them to a file and pass --notes FILE"
    fi
fi
NOTES="$(grep -v '^#' "$DRAFT" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' | sed '/./,$!d')"
[ -n "$NOTES" ] || fail "the notes are empty, so nothing was released"

echo
echo "Notes:"
printf '%s\n' "$NOTES" | sed 's/^/  /'
echo

if $DRY_RUN; then
    echo "Dry run: the checks passed. Nothing was changed."
    exit 0
fi

# MARK: Tests, tag, push

echo "Running the tests..."
run_tests > "$DRAFT.log" 2>&1 || { tail -30 "$DRAFT.log"; fail "the tests failed, so nothing was released"; }

if [ -n "$VERSION_FILE" ]; then
    printf '%s\n' "$NEW" > "$VERSION_FILE"
    git add "$VERSION_FILE"
    git commit --quiet -m "Release $NEW"
fi
if $TAG_SUBJECT; then
    printf 'Release %s\n\n%s\n' "$TAG" "$NOTES" | git tag -a "$TAG" -F -
else
    printf '%s\n' "$NOTES" | git tag -a "$TAG" -F -
fi
# Both or neither, so the tag never points at a commit GitHub's main doesn't have.
PUSH=("$TAG")
[ -n "$VERSION_FILE" ] && PUSH=(main "$TAG")
git push --quiet --atomic origin "${PUSH[@]}" || {
    git tag -d "$TAG" > /dev/null
    [ -n "$VERSION_FILE" ] && git reset --quiet --hard HEAD~1
    if [ -n "$VERSION_FILE" ]; then fail "the push failed. The release commit and the tag were undone"; fi
    fail "the push failed. The tag was undone"
}
echo "Pushed $TAG."

# MARK: Watch and check

echo "Waiting for the release workflow..."
RUN=""
for _ in $(seq 1 30); do
    RUN="$(gh run list -R "$REPO" --workflow release.yml --branch "$TAG" -L 1 --json databaseId --jq '.[0].databaseId // empty')"
    [ -n "$RUN" ] && break
    sleep 5
done
[ -n "$RUN" ] || fail "the release workflow didn't start. See https://github.com/$REPO/actions"
if ! gh run watch "$RUN" -R "$REPO" --exit-status --interval 20 > /dev/null; then
    echo "The release workflow failed: https://github.com/$REPO/actions/runs/$RUN" >&2
    echo "Fix the cause, then run: gh run rerun $RUN -R $REPO --failed" >&2
    exit 1
fi

DMG="$(dmg_name "$TAG")"
gh release view "$TAG" -R "$REPO" --json isDraft,assets \
    --jq "select(.isDraft == false) | .assets[].name" | grep -qx "$DMG" \
    || fail "the release has no $DMG, or is still a draft"
gh api "repos/$REPO/contents/appcast.xml?ref=main" --jq .content | base64 --decode \
    | grep -q "<sparkle:shortVersionString>$NEW</sparkle:shortVersionString>" \
    || fail "the appcast on main doesn't list $NEW"
gh api "repos/$TAP/contents/Casks/$CASK.rb?ref=main" --jq .content | base64 --decode \
    | grep -q "version \"$NEW\"" \
    || fail "the cask in $TAP isn't at $NEW"
git pull --quiet --ff-only origin main

echo "Released $APP_NAME $NEW: https://github.com/$REPO/releases/tag/$TAG"
echo "The appcast and the Homebrew cask list it, so Sparkle and brew upgrade offer it now."
