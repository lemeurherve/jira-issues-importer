#!/usr/bin/env bash

set -e -o pipefail

# shellcheck source=gh-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/gh-retry.sh"

# Archives again the repositories unarchived by ./unarchive-repos.sh once their issues are imported:
# closes every open issue (as "not planned", with a comment) and then archives the repository.
# Each repository is removed from the list once archived, so the script can be re-run after a failure.
#
# Usage: ./archive-repos.sh [--dry-run] [<repos-file>]
#   <repos-file>  owner/repo per line, default: unarchived-repos.txt (written by ./unarchive-repos.sh)
#
# ARCHIVE_CLOSE_COMMENT overrides the comment left on each closed issue.
# Requires admin access to the repositories.

DRY_RUN=false
if [ "$1" = "--dry-run" ]; then
  DRY_RUN=true
  shift
fi
REPOS_FILE=${1:-unarchived-repos.txt}
CLOSE_COMMENT=${ARCHIVE_CLOSE_COMMENT:-"Closing this issue as this repository is no longer maintained and is being archived."}

if [ ! -f "$REPOS_FILE" ]; then
  echo "Error: ${REPOS_FILE} not found"
  exit 1
fi

# Read the whole list first as the file is rewritten while processing
mapfile -t SLUGS < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$REPOS_FILE" | grep -v '^$' || true)
echo "${#SLUGS[@]} repositories to archive from ${REPOS_FILE}"

for SLUG in "${SLUGS[@]}"; do
  ARCHIVED=$(gh_retry api "repos/${SLUG}" --jq '.archived')
  if [ "$ARCHIVED" = "true" ]; then
    echo "${SLUG}: already archived"
  else
    OPEN_ISSUES=$(gh_retry issue list -R "${SLUG}" --state open --limit 10000 --json number --jq '.[].number')
    COUNT=$(echo "$OPEN_ISSUES" | grep -c . || true)
    if [ "$DRY_RUN" = true ]; then
      echo "${SLUG}: would close ${COUNT} open issues and archive"
      continue
    fi
    echo "${SLUG}: closing ${COUNT} open issues"
    while IFS= read -r NUMBER; do
      [ -z "$NUMBER" ] && continue
      gh_retry issue close "$NUMBER" -R "${SLUG}" --reason "not planned" --comment "${CLOSE_COMMENT}"
      # Stay under GitHub's secondary rate limit for content creation
      sleep 2
    done <<< "$OPEN_ISSUES"
    gh_retry repo archive "${SLUG}" --yes
    echo "${SLUG}: archived"
  fi
  if [ "$DRY_RUN" = false ]; then
    # Done with this one: drop it from the list
    grep -vx "${SLUG}" "$REPOS_FILE" > "${REPOS_FILE}.tmp" || true
    mv "${REPOS_FILE}.tmp" "$REPOS_FILE"
  fi
done
