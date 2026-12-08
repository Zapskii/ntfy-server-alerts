#!/usr/bin/env bash
# ntfy SSH notification watcher for auth log events.
# Alternative to the PAM hook. Runs as a systemd service.
#
# Install:
#   sudo cp ntfy-ssh-authlog.sh /usr/local/bin/ntfy-ssh-authlog.sh
#   sudo chmod 755 /usr/local/bin/ntfy-ssh-authlog.sh
#   sudo cp ntfy-ssh-authlog.service /etc/systemd/system/ntfy-ssh-authlog.service
#   sudo systemctl daemon-reload
#   sudo systemctl enable --now ntfy-ssh-authlog
#
# This script uses the same config file as the PAM hook:
#   /etc/ntfy-ssh/ntfy-ssh.conf
#
# The script auto-detects the log backend:
#   - /var/log/auth.log on Debian/Ubuntu and other syslog-based systems
#   - journalctl -u sshd on RHEL/CentOS/Fedora/Arch/Amazon Linux and other
#     systemd-journald based systems

set -euo pipefail

CONFIG_FILE="/etc/ntfy-ssh/ntfy-ssh.conf"

# Defaults
NTFY_ENDPOINT=""
NTFY_TOPIC=""
NTFY_ACCESS_TOKEN=""
NTFY_LOGIN_PRIORITY="3"
NTFY_LOGOUT_PRIORITY="2"
NTFY_FAILED_PRIORITY="4"

HOSTNAME="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"
AUTH_LOG="/var/log/auth.log"

send_ntfy() {
  local title="$1"
  local message="$2"
  local tags="$3"
  local priority="$4"

  local headers=(-H "Title: ${title}" -H "Tags: ${tags}" -H "X-Priority: ${priority}")
  if [[ -n "$NTFY_ACCESS_TOKEN" ]]; then
    headers+=("-H" "Authorization: Bearer ${NTFY_ACCESS_TOKEN}")
  fi

  curl --silent --show-error --fail --max-time 10 \
    "${headers[@]}" \
    --data-raw "$message" \
    "$URL" >/dev/null 2>&1 || true
}

# Determine the best available log backend.
choose_backend() {
  if [[ -r "$AUTH_LOG" ]]; then
    echo "authlog"
  elif command -v journalctl >/dev/null 2>&1; then
    echo "journalctl"
  else
    echo "none"
  fi
}

# Pre-compile regexes in variables to avoid bash [[ =~ ]] quoting issues.
re_login='Accepted [^ ]+ for ([^ ]+) from ([^ ]+)'
re_failed='Failed (password|publickey) for ([^ ]+) from ([^ ]+)'
re_invalid='Invalid user ([^ ]*) from ([^ ]+)'
# Logged once per session however it ends (clean exit, dropped link, timeout).
re_logout='pam_unix\(sshd:session\): session closed for user ([^ ]+)'

# Turn one log line into at most one alert. Must always return 0: under set -e
# a non-zero return kills the watcher.
process_line() {
  local line="$1"

  # Skip non-SSH lines and preauth noise.
  [[ "$line" == *"sshd"* ]] || return 0
  [[ "$line" == *"[preauth]"* ]] && return 0

  local title message tags priority
  if [[ "$line" =~ $re_login ]]; then
    title="SSH login"
    message="User ${BASH_REMATCH[1]} logged in from ${BASH_REMATCH[2]}"
    tags="computer,ssh,login"
    priority="$NTFY_LOGIN_PRIORITY"
  elif [[ "$line" =~ $re_failed ]]; then
    # "Failed ... for invalid user x" does not match: the "Invalid user" line
    # for the same connection already alerted.
    title="SSH failed"
    message="Failed login for ${BASH_REMATCH[2]} from ${BASH_REMATCH[3]}"
    tags="warning,ssh,failed"
    priority="$NTFY_FAILED_PRIORITY"
  elif [[ "$line" =~ $re_invalid ]]; then
    title="SSH failed"
    message="Invalid user ${BASH_REMATCH[1]} from ${BASH_REMATCH[2]}"
    tags="warning,ssh,failed"
    priority="$NTFY_FAILED_PRIORITY"
  elif [[ "$line" =~ $re_logout ]]; then
    title="SSH logout"
    message="User ${BASH_REMATCH[1]} logged out"
    tags="computer,ssh,logout"
    priority="$NTFY_LOGOUT_PRIORITY"
  else
    return 0
  fi

  send_ntfy "${title}: ${HOSTNAME}" \
    "${message} at $(date -u '+%Y-%m-%d %H:%M:%S UTC')" \
    "$tags" "$priority"
}

main() {
  if [[ -r "$CONFIG_FILE" ]]; then
    set -a
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    set +a
  fi

  if [[ -z "$NTFY_ENDPOINT" || -z "$NTFY_TOPIC" ]]; then
    echo "Config missing: ${CONFIG_FILE}" >&2
    exit 1
  fi
  URL="${NTFY_ENDPOINT%/}/${NTFY_TOPIC}"

  local backend
  backend="$(choose_backend)"

  # Stream new events only (-n 0).
  case "$backend" in
    authlog)
      tail -F -n 0 "$AUTH_LOG" 2>&1 ;;
    journalctl)
      # sshd.service (RHEL/Fedora/Arch), ssh.service (Debian/Ubuntu).
      journalctl -u sshd.service -u ssh.service -f -n 0 --no-pager 2>&1 ;;
    *)
      echo "Cannot read ${AUTH_LOG} and journalctl is not available." >&2
      exit 1 ;;
  esac | while read -r line; do
    process_line "$line"
  done
}

# Run only when executed, so the test can source this file.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
