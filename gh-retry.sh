# shellcheck shell=bash
# Source this file to get gh_retry: runs `gh` with the given arguments, retrying when GitHub
# answers with a transient error (5xx, rate limit) or the connection fails. Other errors
# (e.g. 404, 422) fail straight away. stdout is passed through untouched so the function
# can be used in pipes and command substitutions like gh itself.
#
#   gh_retry api -X PATCH "repos/${OWNER}/${REPO}/issues/1" --field type=Bug
#
# GH_RETRY_MAX_ATTEMPTS (default 8) sets how many times the command is tried in total.

gh_retry() {
  local max_attempts=${GH_RETRY_MAX_ATTEMPTS:-8}
  local attempt=1 delay status err_file
  err_file=$(mktemp)
  while true; do
    status=0
    gh "$@" 2>"$err_file" || status=$?
    cat "$err_file" >&2
    if [ "$status" -eq 0 ]; then
      rm -f "$err_file"
      return 0
    fi
    if [ "$attempt" -ge "$max_attempts" ] || ! grep -q -i -E \
      'HTTP (429|5[0-9][0-9])|status code:? (429|5[0-9][0-9])|bad gateway|service unavailable|gateway time-?out|internal server error|something went wrong while executing your query|rate limit|no server is currently available|timeout|timed out|connection reset|connection refused|unexpected EOF|TLS handshake|no such host' \
      "$err_file"; then
      rm -f "$err_file"
      return "$status"
    fi
    delay=$((10 * 2 ** (attempt - 1)))
    [ "$delay" -gt 300 ] && delay=300
    # GitHub asks to wait at least a minute after hitting a secondary rate limit
    if grep -q -i 'rate limit' "$err_file" && [ "$delay" -lt 60 ]; then
      delay=60
    fi
    echo "gh $1 $2 failed with a transient error (attempt ${attempt}/${max_attempts}), retrying in ${delay}s" >&2
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}
