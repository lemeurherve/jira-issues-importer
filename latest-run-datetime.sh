#!/usr/bin/env bash

set -e -o pipefail

# Prints the datetime (YYYYmmdd-HHMMSS) of the latest orchestrate-migration.sh run,
# so that a failed component can be resumed with the same output files:
#
#   ./orchestrate-migration.sh --component <name> --from-step 5 \
#     --datetime "$(./latest-run-datetime.sh <name>)" components.txt
#
# Usage: ./latest-run-datetime.sh [<component>]
#
# Looks first for a jira-keys-to-github-id_<datetime>.txt mapping file left behind by a failed
# import, then falls back to the newest logs/<component>-<datetime>.log file. If <component> is
# given, only that component's logs are considered.

COMPONENT="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

DATETIME_REGEX='^[0-9]{8}-[0-9]{6}$'

# Prints the latest datetime found in files matching <prefix>*<suffix>
# (datetimes sort lexically, so the greatest one is the latest)
latest_datetime() {
  local prefix=$1 suffix=$2 file candidate latest=""
  for file in "$prefix"*"$suffix"; do
    [ -f "$file" ] || continue
    candidate=${file#"$prefix"}
    candidate=${candidate%"$suffix"}
    # Only keep exact <prefix><datetime><suffix> matches, e.g. not "foo-bar-<datetime>.log" for "foo"
    [[ "$candidate" =~ $DATETIME_REGEX ]] || continue
    [[ "$candidate" > "$latest" ]] && latest=$candidate
  done
  echo "$latest"
}

# A mapping file in the working directory means the run that wrote it has not been archived yet.
# Only trust it for a specific component if that component has a log with the same datetime.
mapping_datetime=$(latest_datetime "jira-keys-to-github-id_" ".txt")
if [ -n "$mapping_datetime" ]; then
  if [ -z "$COMPONENT" ] || [ -f "logs/${COMPONENT}-${mapping_datetime}.log" ]; then
    echo "$mapping_datetime"
    exit 0
  fi
fi

if [ -n "$COMPONENT" ]; then
  log_datetime=$(latest_datetime "logs/${COMPONENT}-" ".log")
else
  # Component names may contain "-", so take the datetime from the end of each log name
  log_datetime=""
  for file in logs/*-*.log; do
    [ -f "$file" ] || continue
    candidate=${file%.log}
    candidate=${candidate: -15}
    [[ "$candidate" =~ $DATETIME_REGEX ]] || continue
    [[ "$candidate" > "$log_datetime" ]] && log_datetime=$candidate
  done
fi

if [ -z "$log_datetime" ]; then
  echo "Error: no previous run found${COMPONENT:+ for component '$COMPONENT'}" >&2
  exit 1
fi

echo "$log_datetime"
