#!/usr/bin/env bash

set -e -o pipefail

# shellcheck source=gh-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/gh-retry.sh"

# Run this over imported issues to set the reason they were closed with from their Jira resolution.
# The issue import API can only mark an issue closed, so every closed issue is imported as "completed",
# including ones resolved as Won't Fix, Not A Defect, Duplicate, ...
#
# Usage: ./post_process_close_reasons.sh <owner> <repo> [--dry-run]
#   Safe to run again, and over repositories migrated before this step existed: issues that already
#   have the right reason are skipped.

OWNER=${1:?owner required}
REPO=${2:?repo required}
DRY_RUN=false
[ "${3:-}" = "--dry-run" ] && DRY_RUN=true

github_repo="${OWNER}/${REPO}"

# resolution label (see proper_label_str):GitHub state_reason
# Fixed and Done stay "completed"
REASONS="duplicate:duplicate
wont-fix:not_planned
wont-do:not_planned
not-a-defect:not_planned
cannot-reproduce:not_planned
incomplete:not_planned
postponed:not_planned"

changed=0
while IFS=: read -r resolution reason; do
  # gh reports stateReason in upper case, e.g. NOT_PLANNED
  wanted=$(tr '[:lower:]' '[:upper:]' <<<"$reason")
  numbers=$(gh_retry issue list -R "$github_repo" --state closed --limit 100000 \
    --label imported-jira-issue --label "resolution:${resolution}" \
    --json number,stateReason --jq ".[] | select(.stateReason != \"${wanted}\") | .number")
  [ -z "$numbers" ] && continue
  echo "resolution:${resolution} -> ${reason}: $(wc -l <<<"$numbers" | tr -d ' ') issues"
  while IFS= read -r number; do
    if [ "$DRY_RUN" = true ]; then
      echo "  would set #${number} to ${reason}"
    else
      gh_retry api -X PATCH "repos/${github_repo}/issues/${number}" \
        -f state=closed -f state_reason="${reason}" --silent </dev/null
      echo "  #${number} -> ${reason}"
    fi
    changed=$((changed + 1))
  done <<<"$numbers"
done <<<"$REASONS"

if [ "$DRY_RUN" = true ]; then
  echo "${changed} issues in ${github_repo} would get a new close reason"
else
  echo "Set the close reason of ${changed} issues in ${github_repo}"
fi
