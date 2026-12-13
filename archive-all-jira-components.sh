#!/usr/bin/env bash

set -e -o pipefail

# Archives every component of the Jira project that is not archived yet, e.g. once all issues are migrated.
# Archived components stay on existing issues and in JQL searches, but can't be picked for new issues.
#
# Usage: ./archive-all-jira-components.sh [--dry-run] [--keep <component>]...
#   --dry-run           list the components that would be archived, with how many issues each still has
#   --keep <component>  leave this component active (repeatable), e.g. --keep matrix-auth-plugin
#
# Uses JIRA_MIGRATION_JIRA_URL, JIRA_MIGRATION_JIRA_TOKEN and JIRA_MIGRATION_JIRA_PROJECT_NAME,
# from the environment or .env. Requires permission to administer the project.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/.env" ]; then
  set -a
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/.env"
  set +a
fi
: "${JIRA_MIGRATION_JIRA_URL:?Missing JIRA_MIGRATION_JIRA_URL (e.g. https://issues.jenkins.io)}"
: "${JIRA_MIGRATION_JIRA_TOKEN:?Missing JIRA_MIGRATION_JIRA_TOKEN}"
: "${JIRA_MIGRATION_JIRA_PROJECT_NAME:?Missing JIRA_MIGRATION_JIRA_PROJECT_NAME (e.g. JENKINS)}"

DRY_RUN=false
KEEP=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --keep) KEEP+=("${2:?--keep needs a component name}"); shift ;;
    *) echo "Usage: $0 [--dry-run] [--keep <component>]..."; exit 1 ;;
  esac
  shift
done

JIRA="${JIRA_MIGRATION_JIRA_URL%/}"
PROJECT="$JIRA_MIGRATION_JIRA_PROJECT_NAME"
AUTH="Authorization: Bearer ${JIRA_MIGRATION_JIRA_TOKEN}"

# Retries Jira calls on server errors and rate limiting; prints the body, fails on other errors
jira() {
  local method=$1 url=$2 data=${3:-} attempt status body
  body=$(mktemp)
  for attempt in 1 2 3 4 5 6; do
    status=$(curl -s -o "$body" -w '%{http_code}' -X "$method" -H "$AUTH" -H 'Content-Type: application/json' \
      ${data:+--data "$data"} "$url") || status=000
    case "$status" in
      2??) cat "$body"; rm -f "$body"; return 0 ;;
      000|429|5??) echo "Jira returned HTTP ${status} for ${method} ${url}, retrying (attempt ${attempt})" >&2
                   sleep $((10 * attempt)) ;;
      *) echo "Jira returned HTTP ${status} for ${method} ${url}: $(cat "$body")" >&2; rm -f "$body"; return 1 ;;
    esac
  done
  echo "Giving up on ${method} ${url}" >&2
  rm -f "$body"
  return 1
}

echo "Fetching components of ${PROJECT}"
COMPONENTS_JSON=$(jira GET "${JIRA}/rest/api/2/project/${PROJECT}/components")
KEEP_JSON=$(printf '%s\n' "${KEEP[@]}" | jq -R . | jq -s 'map(select(. != ""))')
ACTIVE=$(echo "$COMPONENTS_JSON" | jq -c --argjson keep "$KEEP_JSON" \
  '[.[] | select(.archived != true and .deleted != true) | select(.name as $n | $keep | index($n) | not) | {id, name}]')
echo "$(echo "$COMPONENTS_JSON" | jq length) components, $(echo "$ACTIVE" | jq length) active to archive (${#KEEP[@]} kept)"

# Count the issues still in each component (one search over the project rather than one per component)
declare -A ISSUES
start=0
while :; do
  page=$(jira GET "${JIRA}/rest/api/2/search?jql=$(jq -rn --arg q "project = ${PROJECT}" '$q|@uri')&fields=components&maxResults=1000&startAt=${start}")
  while IFS= read -r name; do
    [ -n "$name" ] && ISSUES["$name"]=$(( ${ISSUES["$name"]:-0} + 1 ))
  done < <(echo "$page" | jq -r '.issues[].fields.components[].name')
  start=$((start + $(echo "$page" | jq '.issues | length')))
  [ "$start" -lt "$(echo "$page" | jq '.total')" ] || break
done

WITH_ISSUES=0
ARCHIVED=0
while IFS=$'\t' read -r id name; do
  [ -z "$id" ] && continue
  count=${ISSUES["$name"]:-0}
  [ "$count" -gt 0 ] && WITH_ISSUES=$((WITH_ISSUES + 1))
  if [ "$DRY_RUN" = true ]; then
    echo "would archive: ${name} (${count} issues)"
    continue
  fi
  jira PUT "${JIRA}/rest/api/2/component/${id}" '{"archived": true}' > /dev/null
  ARCHIVED=$((ARCHIVED + 1))
  echo "archived: ${name} (${count} issues)"
done < <(echo "$ACTIVE" | jq -r '.[] | [.id, .name] | @tsv')

if [ "$DRY_RUN" = true ]; then
  echo "Dry run: $(echo "$ACTIVE" | jq length) components would be archived, ${WITH_ISSUES} of them still have issues"
else
  echo "Archived ${ARCHIVED} components (${WITH_ISSUES} still had issues)"
fi
