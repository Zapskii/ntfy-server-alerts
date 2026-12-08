#!/usr/bin/env bash
# Feeds sample log lines to the watcher. Run: bash ntfy-linux/test-ssh-authlog.sh
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/ntfy-ssh-authlog.sh"
send_ntfy() { echo "$1|$2"; }
HOSTNAME=h

# check <expected "title|message prefix", or empty for no alert> <log line>
check() {
  local out
  out="$(process_line "$2")"
  if [[ -z "$1" && -z "$out" ]] || [[ -n "$1" && "$out" == "$1 at "* && "$out" != *$'\n'* ]]; then
    return 0
  fi
  echo "FAIL: $2 -> '${out}'" >&2
  exit 1
}

# Called directly (not in $()) so set -e catches a non-zero return.
process_line 'CRON[1]: pam_unix(cron:session): session opened for user root'

check '' 'CRON[1]: pam_unix(cron:session): session closed for user root'
check 'SSH login: h|User a logged in from 10.0.0.1' 'sshd[2]: Accepted publickey for a from 10.0.0.1 port 5 ssh2'
check 'SSH login: h|User a logged in from 10.0.0.1' 'sshd[2]: Accepted keyboard-interactive/pam for a from 10.0.0.1 port 5 ssh2'
check 'SSH failed: h|Failed login for a from 10.0.0.1' 'sshd[3]: Failed password for a from 10.0.0.1 port 5 ssh2'
check 'SSH failed: h|Invalid user x from 10.0.0.2' 'sshd[4]: Invalid user x from 10.0.0.2 port 5'
check '' 'sshd[4]: Failed password for invalid user x from 10.0.0.2 port 5 ssh2'
check 'SSH logout: h|User a logged out' 'sshd[5]: pam_unix(sshd:session): session closed for user a'
check '' 'sshd[5]: Disconnected from user a 10.0.0.1 port 5'
check '' 'sshd[6]: Connection closed by authenticating user root 10.0.0.3 port 5 [preauth]'

echo "All tests passed"
