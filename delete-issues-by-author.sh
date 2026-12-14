#!/usr/bin/env bash
# Deletes every issue (not pull request) in a repository that was opened by one author, for example a
# duplicate Jira import into a repository whose maintainer had already migrated its issues.
#
# Usage: ./delete-issues-by-author.sh owner/repo [author] [--keep=N,N,...] [--yes]
#   author defaults to jenkins-infra-bot. --keep lists issue numbers not to delete.
#   Without --yes it only lists what would be deleted.
#
# Deleting an issue can't be undone and needs admin rights on the repository. The issues being deleted
# are written to deleted-issues-<owner>-<repo>.tsv before anything is deleted.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=gh-retry.sh
source "$script_dir/gh-retry.sh"

repo=""
author="jenkins-infra-bot"
confirm=false
keep=""
for arg in "$@"; do
  case "$arg" in
    --yes) confirm=true ;;
    --keep=*) keep="${arg#--keep=}" ;;
    */*) repo="$arg" ;;
    *) author="$arg" ;;
  esac
done
if [[ -z "$repo" ]]; then
  echo "Usage: $0 owner/repo [author] [--keep=N,N,...] [--yes]" >&2
  exit 1
fi

record="deleted-issues-${repo/\//-}.tsv"
issues="$(gh_retry issue list -R "$repo" --author "$author" --state all --limit 10000 \
  --json number,id,title,author \
  --jq ".[] | select(.author.login == \"$author\") | select(.number as \$n | \"$keep\" | split(\",\") | index(\$n | tostring) | not) | [.number, .id, .title] | @tsv")"

if [[ -z "$issues" ]]; then
  echo "No issues by $author in $repo"
  exit 0
fi
count="$(wc -l <<<"$issues" | tr -d ' ')"

if [[ "$confirm" != true ]]; then
  cut -f1,3 <<<"$issues"
  echo
  echo "$count issues by $author in $repo would be deleted. Re-run with --yes to delete them."
  exit 0
fi

printf '%s\n' "$issues" > "$record"
echo "Deleting $count issues by $author in $repo (list saved to $record)"

deleted=0
failed=0
while IFS=$'\t' read -r number id _title; do
  if gh_retry api graphql -f query='mutation($id: ID!) { deleteIssue(input: {issueId: $id}) { clientMutationId } }' \
    -f id="$id" >/dev/null </dev/null; then
    deleted=$((deleted + 1))
    echo "Deleted #$number ($deleted/$count)"
  else
    failed=$((failed + 1))
    echo "Failed to delete #$number" >&2
  fi
done <<<"$issues"

echo "Deleted $deleted, failed $failed"
[[ "$failed" -eq 0 ]]
