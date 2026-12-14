#!/usr/bin/env bash

set -e -o pipefail

# shellcheck source=gh-retry.sh
source "$(dirname "${BASH_SOURCE[0]}")/gh-retry.sh"

# Sets the close reason of every imported Jira issue in an organization from its Jira resolution, for
# repositories migrated before post_process_close_reasons.sh was part of the migration. The issue
# import API marks every closed issue "completed", including Won't Fix, Not A Defect, Duplicate, ...
#
# Usage: ./backfill_close_reasons.sh [org] [--dry-run]
#   org defaults to jenkinsci. --dry-run only counts the issues that need changing.
#
# Finds the issues with the search API, so no repository needs to be listed. Search returns at most
# 1000 results per query, so it searches again after each batch until nothing is left; fixed issues
# drop out of the results. Every issue changed is appended to close-reasons-backfill.log, and issues
# in it are skipped (archived repositories are read-only and are left out), so the script can be stopped and started again at any time.
#
# BACKFILL_DELAY (default 1) is the pause in seconds after each change, to stay under GitHub's
# secondary rate limit for content-changing requests.

ORG=jenkinsci
DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    *) ORG="$arg" ;;
  esac
done

LOG_FILE=close-reasons-backfill.log
DELAY=${BACKFILL_DELAY:-1}
# Hitting the secondary rate limit can mean waiting a long time, keep retrying
export GH_RETRY_MAX_ATTEMPTS=${GH_RETRY_MAX_ATTEMPTS:-30}
touch "$LOG_FILE"
ERR_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE"' EXIT

# resolution label (see proper_label_str):GitHub state_reason. Fixed and Done stay "completed".
REASONS="duplicate:duplicate
wont-fix:not_planned
wont-do:not_planned
not-a-defect:not_planned
cannot-reproduce:not_planned
incomplete:not_planned
postponed:not_planned"

# Search allows 30 requests a minute
search() {
  sleep 2.1
  gh_retry api -X GET search/issues -f q="$1" -f per_page=100 -f page="$2" -f sort=created -f order=asc "${@:3}"
}

total_changed=0
while IFS=: read -r resolution reason; do
  # Issues in archived repositories are read-only
  query="org:${ORG} archived:false is:issue is:closed reason:completed label:imported-jira-issue label:resolution:${resolution}"

  if [ "$DRY_RUN" = true ]; then
    echo "resolution:${resolution} -> ${reason}: $(search "$query" 1 --jq .total_count) issues"
    continue
  fi

  stale_searches=0
  while true; do
    remaining=$(search "$query" 1 --jq .total_count)
    echo "resolution:${resolution} -> ${reason}: ${remaining} issues left"
    [ "$remaining" -eq 0 ] && break

    # One batch: up to the 1000 results search returns, minus the ones already done
    batch=""
    for page in 1 2 3 4 5 6 7 8 9 10; do
      items=$(search "$query" "$page" --jq '.items[] | "\(.repository_url | sub(".*/repos/"; ""))#\(.number)"')
      [ -z "$items" ] && break
      batch+="${items}"$'\n'
    done
    batch=$(grep -v -x -F -f <(cut -f1 "$LOG_FILE") <<<"$batch" | grep . || true)

    if [ -z "$batch" ]; then
      # Every result is an issue already changed: the search index hasn't caught up yet
      stale_searches=$((stale_searches + 1))
      if [ "$stale_searches" -ge 10 ]; then
        echo "Search still returns only issues that were already changed, moving on"
        break
      fi
      echo "Waiting for the search index to catch up..."
      sleep 60
      continue
    fi
    stale_searches=0

    while IFS= read -r issue; do
      if ! gh_retry api -X PATCH "repos/${issue%#*}/issues/${issue#*#}" \
        -f state=closed -f state_reason="${reason}" --silent </dev/null 2>"$ERR_FILE"; then
        cat "$ERR_FILE" >&2
        if grep -q -i 'archived' "$ERR_FILE"; then
          # The repository was archived after the search index saw it: skip it, and don't try again
          printf '%s\tskipped-archived\n' "$issue" >> "$LOG_FILE"
          echo "  ${issue} skipped, the repository is archived"
          continue
        fi
        exit 1
      fi
      printf '%s\t%s\n' "$issue" "$reason" >> "$LOG_FILE"
      total_changed=$((total_changed + 1))
      echo "  ${issue} -> ${reason} (${total_changed} this run)"
      sleep "$DELAY"
    done <<<"$batch"
  done
done <<<"$REASONS"

if [ "$DRY_RUN" = false ]; then
  echo "Set the close reason of ${total_changed} issues in ${ORG} (all changes are in ${LOG_FILE})"
fi
