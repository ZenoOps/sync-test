#!/usr/bin/env bash
set -Eeuo pipefail

# Combined repository
ORIGIN_REMOTE="${ORIGIN_REMOTE:-origin}"
BASE_BRANCH="${BASE_BRANCH:-main}"
SYNC_BRANCH="${SYNC_BRANCH:-FNOL_SYNC}"

# Upstream frontend repository
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-hexcode-fe}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-release/v1.0.0}"
TARGET_DIR="${TARGET_DIR:-FNOL_FE}"

# Required only when no earlier sync commit contains an Upstream-To trailer.
# This must be an actual commit from the upstream frontend repository.
INITIAL_FROM_COMMIT="${INITIAL_FROM_COMMIT:-}"

# Informational only. This value is written to the sync commit message and is
# never used to calculate or apply the Git diff.
GITEA_SYNC_START_COMMIT="${GITEA_SYNC_START_COMMIT:-90c210b1fb}"

die() {
    printf '\nERROR: %s\n' "$*" >&2
    exit 1
}

confirm() {
    local answer
    read -r -p "$1 [y/N]: " answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

# Validate the repository and working tree.
git rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    die "Run this script inside the combined Git repository."
cd "$(git rev-parse --show-toplevel)"

[[ -z "$(git status --porcelain)" ]] || {
    git status --short
    die "Commit or stash existing changes before syncing."
}

git remote get-url "$ORIGIN_REMOTE" >/dev/null 2>&1 ||
    die "Remote '$ORIGIN_REMOTE' does not exist."
git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1 ||
    die "Remote '$UPSTREAM_REMOTE' does not exist."

printf '\nFetching %s and %s...\n' "$ORIGIN_REMOTE" "$UPSTREAM_REMOTE"
git fetch "$ORIGIN_REMOTE"
git fetch "$UPSTREAM_REMOTE"

# Open the sync branch, track its remote branch, or create it from main.
if git show-ref --verify --quiet "refs/heads/$SYNC_BRANCH"; then
    git switch "$SYNC_BRANCH"

    if git show-ref --verify --quiet \
        "refs/remotes/$ORIGIN_REMOTE/$SYNC_BRANCH"; then
        git pull --ff-only "$ORIGIN_REMOTE" "$SYNC_BRANCH"
    fi
elif git show-ref --verify --quiet \
    "refs/remotes/$ORIGIN_REMOTE/$SYNC_BRANCH"; then
    git switch --track -c "$SYNC_BRANCH" \
        "$ORIGIN_REMOTE/$SYNC_BRANCH"
else
    git switch -c "$SYNC_BRANCH" "$ORIGIN_REMOTE/$BASE_BRANCH"
fi

# Keep the sync branch based on the latest main branch.
git merge --ff-only "$ORIGIN_REMOTE/$BASE_BRANCH" ||
    die "'$SYNC_BRANCH' has diverged from '$ORIGIN_REMOTE/$BASE_BRANCH'."

# Use the previous Upstream-To trailer as the next starting point.
OLD_FE="$(
    git log -1 \
        --fixed-strings \
        --all-match \
        --grep="Upstream-Remote: $UPSTREAM_REMOTE" \
        --grep="Upstream-Branch: $UPSTREAM_BRANCH" \
        --format='%(trailers:key=Upstream-To,valueonly)' \
        -- "$TARGET_DIR" | xargs
)"

if [[ -z "$OLD_FE" ]]; then
    [[ -n "$INITIAL_FROM_COMMIT" ]] ||
        die "No previous sync metadata was found.

For the first run, provide the actual upstream baseline commit:

    INITIAL_FROM_COMMIT=<upstream-commit-sha> ./sync-frontend-refined.sh"

    OLD_FE="$INITIAL_FROM_COMMIT"
fi

OLD_FE="$(git rev-parse "${OLD_FE}^{commit}" 2>/dev/null)" ||
    die "Starting upstream commit '$OLD_FE' was not found."

NEW_FE="$(
    git rev-parse \
        "${UPSTREAM_REMOTE}/${UPSTREAM_BRANCH}^{commit}" 2>/dev/null
)" || die "Upstream branch '$UPSTREAM_REMOTE/$UPSTREAM_BRANCH' was not found."

[[ "$OLD_FE" != "$NEW_FE" ]] || {
    printf '\nFrontend is already synchronized at %s.\n' "$NEW_FE"
    exit 0
}

git merge-base --is-ancestor "$OLD_FE" "$NEW_FE" ||
    die "The upstream history was rewritten: $OLD_FE is not an ancestor of $NEW_FE."

OLD_SHORT="$(git rev-parse --short=12 "$OLD_FE")"
NEW_SHORT="$(git rev-parse --short=12 "$NEW_FE")"
COMMIT_COUNT="$(git rev-list --count "$OLD_FE..$NEW_FE")"

printf '\nSync range: %s..%s (%s commits)\n\n' \
    "$OLD_SHORT" "$NEW_SHORT" "$COMMIT_COUNT"
git log --reverse --format='  %h  %s' "$OLD_FE..$NEW_FE"
printf '\n'
git diff --stat "$OLD_FE" "$NEW_FE"
printf '\n'

confirm "Apply, commit, and push this sync to $SYNC_BRANCH?" || exit 0

# Apply the upstream difference under the frontend directory.
if ! git diff --binary --full-index "$OLD_FE" "$NEW_FE" |
    git apply --3way --directory="$TARGET_DIR"; then
    git reset --hard HEAD
    git clean -fd -- "$TARGET_DIR"
    die "The frontend patch could not be applied."
fi

git add -A -- "$TARGET_DIR"
git diff --cached --quiet -- "$TARGET_DIR" &&
    die "The upstream range produced no effective changes in '$TARGET_DIR'."

printf '\nApplied changes:\n'
git diff --cached --stat -- "$TARGET_DIR"

COMMIT_MESSAGE_FILE="$(mktemp)"
trap 'rm -f "$COMMIT_MESSAGE_FILE"' EXIT

{
    printf 'sync(frontend): %s %s..%s\n\n' \
        "$UPSTREAM_BRANCH" "$OLD_SHORT" "$NEW_SHORT"
    printf 'Sync upstream frontend changes into %s.\n\n' "$TARGET_DIR"
    printf 'Synchronization tracking started after Gitea commit %s.\n\n' \
        "$GITEA_SYNC_START_COMMIT"
    printf 'Upstream commits included:\n'
    git log --reverse --format='- %h %s' "$OLD_FE..$NEW_FE"
    printf '\n'
    printf 'Gitea-Sync-Started-After: %s\n' "$GITEA_SYNC_START_COMMIT"
    printf 'Upstream-Remote: %s\n' "$UPSTREAM_REMOTE"
    printf 'Upstream-Branch: %s\n' "$UPSTREAM_BRANCH"
    printf 'Upstream-From: %s\n' "$OLD_FE"
    printf 'Upstream-To: %s\n' "$NEW_FE"
    printf 'Upstream-Commit-Count: %s\n' "$COMMIT_COUNT"
    printf 'Target-Directory: %s\n' "$TARGET_DIR"
} > "$COMMIT_MESSAGE_FILE"

printf '\nCommit message:\n----------------------------------------\n'
cat "$COMMIT_MESSAGE_FILE"
printf '%s\n' '----------------------------------------'

git commit -F "$COMMIT_MESSAGE_FILE"
git push --set-upstream "$ORIGIN_REMOTE" "$SYNC_BRANCH"

printf '\nFrontend sync completed: %s..%s\n' "$OLD_FE" "$NEW_FE"
printf 'PR: %s -> %s\n' "$SYNC_BRANCH" "$BASE_BRANCH"
