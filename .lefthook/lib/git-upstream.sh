#!/bin/bash
# Shared upstream detection logic for lefthook scripts.
#
# Sets UPSTREAM and MERGE_BASE variables.
# Source this file from other scripts:
#   source "$(dirname "$0")/lib/git-upstream.sh"
#
# The range to check is MERGE_BASE..HEAD. It starts from the branch's
# upstream, unless the remote default branch has a newer fork point: an
# upstream that was merged (or squash-merged) and then deleted, or a branch
# rebased onto the default branch, would otherwise pull the default branch's
# own commits into the range. Commits already on the default branch were
# checked when they landed (squash merges made on GitHub carry its signature,
# not a local one), so they are left out in those cases. A live upstream that
# has the default branch merged into it keeps its range, which still includes
# the merged-in commits.
#
# origin/HEAD can point at a branch that no longer exists (a clone made before
# the default branch was renamed), so it is used only when it resolves.

DEFAULT_BRANCH=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) &&
  git rev-parse --verify --quiet "$DEFAULT_BRANCH^{commit}" >/dev/null ||
  DEFAULT_BRANCH="origin/main"

UPSTREAM=$(git rev-parse --abbrev-ref --symbolic-full-name "@{u}" 2>/dev/null) || UPSTREAM="$DEFAULT_BRANCH"

MERGE_BASE=$(git merge-base "$UPSTREAM" HEAD 2>/dev/null) || {
  echo "Failed to find merge-base with $UPSTREAM" >&2
  exit 1
}

if [[ "$UPSTREAM" != "$DEFAULT_BRANCH" ]]; then
  DEFAULT_BASE=$(git merge-base "$DEFAULT_BRANCH" HEAD 2>/dev/null) || DEFAULT_BASE=""
  if [[ -n "$DEFAULT_BASE" && "$DEFAULT_BASE" != "$MERGE_BASE" ]] &&
    git merge-base --is-ancestor "$MERGE_BASE" "$DEFAULT_BASE"; then
    UPSTREAM="$DEFAULT_BRANCH"
    MERGE_BASE="$DEFAULT_BASE"
  fi
fi
