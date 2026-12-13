#!/usr/bin/env bash

set -e -o pipefail

# shellcheck source=gh-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/gh-retry.sh"

# Unarchives the GitHub repositories of a components file so their Jira issues can be imported.
# Each repository this script unarchives is recorded in unarchived-repos.txt, which
# ./archive-repos.sh uses afterwards to close their open issues and archive them again.
# Repositories that are not archived are left alone and not recorded, so they won't be archived later.
#
# Usage: ./unarchive-repos.sh [--dry-run] <components-file>
# Example: ./unarchive-repos.sh components-archived-repos.txt
#
# The GitHub organization is taken from JIRA_MIGRATION_GITHUB_NAME (default: jenkinsci).
# Requires admin access to the repositories.

STATE_FILE="unarchived-repos.txt"
DRY_RUN=false
if [ "$1" = "--dry-run" ]; then
  DRY_RUN=true
  shift
fi
COMPONENTS_FILE=${1:?Usage: $0 [--dry-run] <components-file>}
OWNER=${JIRA_MIGRATION_GITHUB_NAME:-jenkinsci}

touch "$STATE_FILE"

# component:repo lines, ignoring comments and blank lines
REPOS=$(sed -e 's/#.*//' "$COMPONENTS_FILE" | awk -F: 'NF >= 2 { gsub(/[[:space:]]/, "", $2); if ($2 != "") print $2 }' | sort -u)
echo "$(echo "$REPOS" | grep -c .) repositories in ${COMPONENTS_FILE}"

while IFS= read -r REPO; do
  [ -z "$REPO" ] && continue
  # A repository given as owner/repo keeps its own owner
  if [[ "$REPO" == */* ]]; then
    SLUG="$REPO"
  else
    SLUG="${OWNER}/${REPO}"
  fi
  ARCHIVED=$(gh_retry api "repos/${SLUG}" --jq '.archived')
  if [ "$ARCHIVED" != "true" ]; then
    echo "${SLUG}: not archived, leaving it alone"
    continue
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "${SLUG}: would unarchive"
    continue
  fi
  gh_retry repo unarchive "${SLUG}" --yes
  grep -qx "${SLUG}" "$STATE_FILE" || echo "${SLUG}" >> "$STATE_FILE"
  echo "${SLUG}: unarchived"
done <<< "$REPOS"

echo "Repositories to archive again afterwards are listed in ${STATE_FILE} ($(grep -c . "$STATE_FILE" || true))"
