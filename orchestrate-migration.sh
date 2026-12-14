#!/usr/bin/env bash

set -e -o pipefail

# Orchestration script for Jira to GitHub migration
# Processes multiple components sequentially from a mapping file

# Usage: ./orchestrate-migration.sh [--resume] [<resume-component-options>] <components-file>
# Example: ./orchestrate-migration.sh components.txt
# Example: ./orchestrate-migration.sh --resume components.txt
#
# Resume a single component that failed part way through (e.g. during the issue import, step 5):
#   ./orchestrate-migration.sh --component <name> --from-step 5 \
#     --datetime "$(./latest-run-datetime.sh <name>)" components.txt
#
#   --component <name>   Only process this component (looked up in the components file),
#                        even if it is already in the checkpoint file
#   --from-step <n>      Skip steps before <n> (1-10); the outputs of the skipped steps must
#                        still be on disk from the failed run. Requires --component and --datetime
#                        when greater than 1
#   --datetime <dt>      Reuse the datetime of a previous run (format YYYYmmdd-HHMMSS) so that
#                        mapping files and logs are appended to rather than started afresh
#   --start-index <n>    Index of the first issue to import in step 5. Defaults to the number of
#                        lines already in jira-keys-to-github-id_<datetime>.txt when resuming
#                        from step 5, otherwise 0

RESUME_MODE=false
COMPONENTS_FILE=""
CHECKPOINT_FILE=".migration-checkpoint"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ONLY_COMPONENT=""
FROM_STEP=1
RESUME_DATETIME=""
START_INDEX=""

usage_error() {
  echo "Error: $*"
  echo "Usage: $0 [--resume] [--component <name> [--from-step <n>] [--datetime <dt>] [--start-index <n>]] <components-file>"
  exit 1
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --resume)
      RESUME_MODE=true
      shift
      ;;
    --component|--from-step|--datetime|--start-index)
      [ $# -ge 2 ] || usage_error "$1 requires a value"
      case $1 in
        --component) ONLY_COMPONENT="$2" ;;
        --from-step) FROM_STEP="$2" ;;
        --datetime) RESUME_DATETIME="$2" ;;
        --start-index) START_INDEX="$2" ;;
      esac
      shift 2
      ;;
    -*)
      usage_error "Unknown option: $1"
      ;;
    *)
      COMPONENTS_FILE="$1"
      shift
      ;;
  esac
done

# Default to components.txt if not specified
if [ -z "$COMPONENTS_FILE" ]; then
  COMPONENTS_FILE="components.txt"
fi

# Validate arguments
if [ ! -f "$COMPONENTS_FILE" ]; then
  echo "Error: Components file not found: $COMPONENTS_FILE"
  exit 1
fi

if ! [[ "$FROM_STEP" =~ ^([1-9]|10)$ ]]; then
  usage_error "--from-step must be a number between 1 and 10"
fi
if [ -n "$START_INDEX" ] && ! [[ "$START_INDEX" =~ ^[0-9]+$ ]]; then
  usage_error "--start-index must be a non-negative number"
fi
if [ -n "$RESUME_DATETIME" ] && ! [[ "$RESUME_DATETIME" =~ ^[0-9]{8}-[0-9]{6}$ ]]; then
  usage_error "--datetime must be in the format YYYYmmdd-HHMMSS (got '$RESUME_DATETIME')"
fi
if [ "$FROM_STEP" -gt 1 ] || [ -n "$START_INDEX" ] || [ -n "$RESUME_DATETIME" ]; then
  [ -n "$ONLY_COMPONENT" ] || usage_error "--from-step, --datetime and --start-index require --component"
fi
if [ "$FROM_STEP" -gt 1 ] && [ -z "$RESUME_DATETIME" ]; then
  usage_error "--from-step requires --datetime (use ./latest-run-datetime.sh to find it)"
fi
if [ -n "$START_INDEX" ] && [ "$FROM_STEP" -gt 5 ]; then
  usage_error "--start-index only applies to step 5, but --from-step is $FROM_STEP"
fi

# Source environment configuration
if [ ! -f "$SCRIPT_DIR/.env" ]; then
  echo "Error: .env file not found in $SCRIPT_DIR"
  echo "Please create a .env file with required JIRA_MIGRATION_* variables"
  exit 1
fi

echo "Loading environment configuration from .env"
source "$SCRIPT_DIR/.env"

# Validate required environment variables
REQUIRED_VARS=(
  "JIRA_MIGRATION_JIRA_PROJECT_NAME"
  "JIRA_MIGRATION_JIRA_URL"
  "JIRA_MIGRATION_JIRA_USER"
  "JIRA_MIGRATION_JIRA_TOKEN"
  "JIRA_MIGRATION_GITHUB_NAME"
  "JIRA_MIGRATION_GITHUB_ACCESS_TOKEN"
  "JIRA_MIGRATION_CREATE_GITHUB_AUTOLINK"
  "JIRA_MIGRATION_REPLACE_EXISTING_GITHUB_AUTOLINK"
)

for var in "${REQUIRED_VARS[@]}"; do
  if [ -z "${!var}" ]; then
    echo "Error: Required environment variable $var is not set in .env"
    exit 1
  fi
done

# Set migration datetime once for consistency (or reuse the one from a previous run)
if [ -n "$RESUME_DATETIME" ]; then
  export JIRA_MIGRATION_CURRENT_DATETIME="$RESUME_DATETIME"
else
  JIRA_MIGRATION_CURRENT_DATETIME=$(date +%Y%m%d-%H%M%S)
  export JIRA_MIGRATION_CURRENT_DATETIME
fi

# Create logs directory if it doesn't exist
mkdir -p logs

# Load checkpoint if resuming
declare -A COMPLETED_COMPONENTS
if [ "$RESUME_MODE" = true ] && [ -f "$CHECKPOINT_FILE" ]; then
  echo "Resume mode enabled. Loading checkpoint..."
  while IFS= read -r component; do
    COMPLETED_COMPONENTS["$component"]=1
  done < "$CHECKPOINT_FILE"
  echo "Found ${#COMPLETED_COMPONENTS[@]} completed components in checkpoint"
fi

# Function to log with timestamp
log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# Function to validate file exists
validate_file() {
  local file=$1
  local description=$2
  if [ ! -f "$file" ]; then
    log "ERROR: Expected output file not found: $file ($description)"
    exit 1
  fi
  log "✓ Validated: $file"
}

# Function to archive component outputs
archive_component_outputs() {
  local component=$1
  local archive_dir="logs/$component"
  local consolidated_mappings_dir="logs/all-mappings"
  
  log "Archiving outputs to $archive_dir"
  mkdir -p "$archive_dir"
  mkdir -p "$consolidated_mappings_dir"
  
  # Move mapping files
  if ls jira-keys-to-github-id*.txt 1> /dev/null 2>&1; then
    # Append external-use mapping to consolidated file
    EXTERNAL_USE_FILE=$(ls jira-keys-to-github-id-for-external-use*.txt 2>/dev/null | head -1)
    if [ -n "$EXTERNAL_USE_FILE" ]; then
      cat "$EXTERNAL_USE_FILE" >> "$consolidated_mappings_dir/jira-keys-to-github-id-for-external-use.txt"
    fi
    mv jira-keys-to-github-id*.txt "$archive_dir/" 2>/dev/null || true
  fi
  
  if [ -f "issue_jira_github_mapping.json" ]; then
    mv issue_jira_github_mapping.json "$archive_dir/"
  fi
  
  # Move watcher and remotelink files
  if ls combined-*.txt 1> /dev/null 2>&1; then
    mv combined-*.txt "$archive_dir/" 2>/dev/null || true
  fi
  
  # Move jira comments file
  if [ -f "jira-comments.txt" ]; then
    mv jira-comments.txt "$archive_dir/"
  fi
  
  log "✓ Archived outputs to $archive_dir"
}

# Function to cleanup temporary files
cleanup_temp_files() {
  log "Cleaning up temporary files"
  
  if [ -d "jira_output" ]; then
    rm -rf jira_output/*
    log "✓ Cleaned jira_output directory"
  fi
}

# Returns success if the given step should run (i.e. it is not before --from-step)
should_run() {
  [ "$1" -ge "$FROM_STEP" ]
}

# Logs that a step is being skipped because of --from-step
skip_step() {
  log ""
  log "Step $1/10: Skipped ($2) because of --from-step $FROM_STEP"
}

# Function to process a single component
process_component() {
  local component=$1
  local github_repo=$2
  local github_owner="$JIRA_MIGRATION_GITHUB_NAME"
  # A repository given as owner/repo in the components file overrides JIRA_MIGRATION_GITHUB_NAME
  # for this component only (each component is processed in its own subshell, see the main loop)
  if [[ "$github_repo" == */* ]]; then
    github_owner="${github_repo%%/*}"
    github_repo="${github_repo#*/}"
    export JIRA_MIGRATION_GITHUB_NAME="$github_owner"
  fi
  local mapping_file="jira-keys-to-github-id_${JIRA_MIGRATION_CURRENT_DATETIME}.txt"
  
  log "=================================================="
  log "Starting migration for component: $component"
  log "Target: $github_owner/$github_repo"
  if [ "$FROM_STEP" -gt 1 ]; then
    log "Resuming from step $FROM_STEP of run $JIRA_MIGRATION_CURRENT_DATETIME"
  fi
  log "=================================================="
  
  # Set component-specific environment variables
  export JIRA_MIGRATION_GITHUB_REPO="$github_repo"
  export JIRA_MIGRATION_JQL_QUERY="project = ${JIRA_MIGRATION_JIRA_PROJECT_NAME} AND component in (\"$component\") ORDER BY issuekey"
  export JIRA_MIGRATION_FILE_PATHS="jira_output/combined.xml"
  export JIRA_MIGRATION_JIRA_PROJECT_DESC=$JIRA_MIGRATION_GITHUB_REPO
  
  # Set non-interactive mode variables
  export JIRA_MIGRATION_DRY_RUN=false
  export JIRA_MIGRATION_REFRESH_MAPPINGS=true

  # Work out which issue the import (step 5) starts from
  if [ -n "$START_INDEX" ]; then
    export JIRA_MIGRATION_START_FROM_INDEX="$START_INDEX"
  elif [ "$FROM_STEP" -eq 5 ] && [ -f "$mapping_file" ]; then
    # Each imported issue appends one line to the mapping file, so its line count is the next index
    JIRA_MIGRATION_START_FROM_INDEX=$(grep -c . "$mapping_file" || true)
    export JIRA_MIGRATION_START_FROM_INDEX
    log "Found $JIRA_MIGRATION_START_FROM_INDEX issues already imported in $mapping_file"
  else
    export JIRA_MIGRATION_START_FROM_INDEX=0
  fi
  
  log "JQL Query: $JIRA_MIGRATION_JQL_QUERY"
  
  # Step 1: Fetch issues from Jira
  if should_run 1; then
    log ""
    log "Step 1/10: Fetching issues from Jira..."
    local fetch_tmp
    fetch_tmp=$(mktemp)
    if ! python3 ./fetch_issues.py 2>&1 | tee "$fetch_tmp"; then
      if grep -q "No results found for the given JQL query." "$fetch_tmp"; then
        log "No Jira issues found for component $component"
        log "Running archive step for $component and skipping remaining migration steps"
        ./jira-archive-component.sh "$component"
        archive_component_outputs "$component"
        cleanup_temp_files
        echo "$component" >> "$CHECKPOINT_FILE"
        log "✓ Component $component archived with no issues to migrate"
      else
        log "ERROR: fetch_issues.py failed for component $component"
        log "Skipping remaining steps for $component and continuing with next component"
        cleanup_temp_files
      fi
      rm -f "$fetch_tmp"
      return 0
    fi
    rm -f "$fetch_tmp"
    validate_file "jira_output/result-0.xml" "Jira issues XML"
  else
    skip_step 1 "fetching issues from Jira"
  fi
  
  # Step 2: Concatenate XML results
  if should_run 2; then
    log ""
    log "Step 2/10: Concatenating XML results..."
    ./concatenate-xml-results.sh
    validate_file "jira_output/combined.xml" "Combined XML"
    
    # Clean up individual result files
    rm -f jira_output/result-*.xml
    log "✓ Cleaned up individual XML files"
  else
    skip_step 2 "concatenating XML results"
    if [ "$FROM_STEP" -le 5 ]; then
      validate_file "jira_output/combined.xml" "Combined XML from the previous run"
    fi
  fi
  
  # Step 3: Retrieve watchers and remote links
  if should_run 3; then
    log ""
    log "Step 3/10: Retrieving watchers and remote links..."
    ./retrieve-watchers-and-remotelinks.sh
    validate_file "combined-remotelinks.txt" "Remote links"
  else
    skip_step 3 "retrieving watchers and remote links"
    if [ "$FROM_STEP" -le 5 ]; then
      validate_file "combined-remotelinks.txt" "Remote links from the previous run"
    fi
  fi
  
  # Step 4: Enable GitHub Issues on repository
  if should_run 4; then
    log ""
    log "Step 4/10: Enabling GitHub Issues on repository..."
    gh api -X PATCH "repos/$github_owner/$github_repo" --field has_issues=true || true
    log "✓ GitHub Issues enabled (or already enabled)"
  else
    skip_step 4 "enabling GitHub Issues"
  fi
  
  # Step 5: Import issues to GitHub
  if should_run 5; then
    log ""
    log "Step 5/10: Importing issues to GitHub (starting from index $JIRA_MIGRATION_START_FROM_INDEX)..."
    python3 -u ./main.py
    validate_file "$mapping_file" "Jira-to-GitHub mapping"
  else
    skip_step 5 "importing issues to GitHub"
    validate_file "$mapping_file" "Jira-to-GitHub mapping from the previous run"
  fi
  
  # Step 6: Post-process epics
  if should_run 6; then
    log ""
    log "Step 6/10: Post-processing epic relationships..."
    ./post_process_epics.sh "$github_owner" "$github_repo"
  else
    skip_step 6 "post-processing epic relationships"
  fi
  
  # Step 7: Post-process issue types
  if should_run 7; then
    log ""
    log "Step 7/10: Post-processing issue types and close reasons..."
    ./post_process_issues.sh "$github_owner" "$github_repo"
    ./post_process_close_reasons.sh "$github_owner" "$github_repo"
  else
    skip_step 7 "post-processing issue types and close reasons"
  fi
  
  # Step 8: Add comments to Jira issues
  if should_run 8; then
    log ""
    log "Step 8/10: Adding migration comments to Jira..."
    export JIRA_GITHUB_MAPPING_FILE="$mapping_file"
    ./jira-commenter.sh
  else
    skip_step 8 "adding migration comments to Jira"
  fi
  
  # Step 9: Archive Jira component
  if should_run 9; then
    log ""
    log "Step 9/10: Archiving Jira component..."
    ./jira-archive-component.sh "$component"
  else
    skip_step 9 "archiving Jira component"
  fi
  
  # Step 10: Create GitHub autolink
  log ""
  log "Step 10/10: Creating GitHub autolink..."
  ./create-github-autolink.sh "$github_owner" "$github_repo"

  # Archive outputs
  log ""
  archive_component_outputs "$component"
  
  # Cleanup temporary files
  cleanup_temp_files
  
  # Mark component as complete
  echo "$component" >> "$CHECKPOINT_FILE"
  
  log ""
  log "✓ Successfully completed migration for component: $component"
  log "=================================================="
  log ""
}

# Main processing loop
log "Starting orchestrated migration"
log "Components file: $COMPONENTS_FILE"
log "Resume mode: $RESUME_MODE"
log "Migration datetime: $JIRA_MIGRATION_CURRENT_DATETIME"
if [ -n "$ONLY_COMPONENT" ]; then
  log "Only processing component: $ONLY_COMPONENT (from step $FROM_STEP)"
fi
log ""

TOTAL_COMPONENTS=0
PROCESSED_COMPONENTS=0
SKIPPED_COMPONENTS=0
FOUND_ONLY_COMPONENT=false

# Read and process components
while IFS=: read -r component github_repo || [ -n "$component" ]; do
  # Skip empty lines and comments
  [[ -z "$component" || "$component" =~ ^[[:space:]]*# ]] && continue
  
  # Drop a trailing "# comment" and trim whitespace
  github_repo=${github_repo%%#*}
  component=$(echo "$component" | xargs)
  github_repo=$(echo "$github_repo" | xargs)
  
  # Only process the requested component when --component is given
  if [ -n "$ONLY_COMPONENT" ]; then
    [ "$component" = "$ONLY_COMPONENT" ] || continue
    FOUND_ONLY_COMPONENT=true
  fi

  TOTAL_COMPONENTS=$((TOTAL_COMPONENTS + 1))
  
  # Check if component already completed (an explicitly requested component always runs)
  if [ -z "$ONLY_COMPONENT" ] && [ "$RESUME_MODE" = true ] && [ -n "${COMPLETED_COMPONENTS[$component]}" ]; then
    log "Skipping already completed component: $component"
    SKIPPED_COMPONENTS=$((SKIPPED_COMPONENTS + 1))
    continue
  fi
  
  # Process the component with logging
  LOG_FILE="logs/${component}-${JIRA_MIGRATION_CURRENT_DATETIME}.log"
  if [ -n "$RESUME_DATETIME" ]; then
    # Keep the log of the run being resumed
    process_component "$component" "$github_repo" 2>&1 | tee -a "$LOG_FILE"
  else
    process_component "$component" "$github_repo" 2>&1 | tee "$LOG_FILE"
  fi
  
  PROCESSED_COMPONENTS=$((PROCESSED_COMPONENTS + 1))
  
done < "$COMPONENTS_FILE"

if [ -n "$ONLY_COMPONENT" ] && [ "$FOUND_ONLY_COMPONENT" = false ]; then
  log "ERROR: Component '$ONLY_COMPONENT' not found in $COMPONENTS_FILE"
  exit 1
fi

log ""
log "=================================================="
log "Migration orchestration complete!"
log "Total components: $TOTAL_COMPONENTS"
log "Processed: $PROCESSED_COMPONENTS"
log "Skipped: $SKIPPED_COMPONENTS"
log "=================================================="
