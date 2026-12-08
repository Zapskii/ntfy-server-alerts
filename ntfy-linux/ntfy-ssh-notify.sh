#!/usr/bin/env bash
# ntfy SSH notification hook for PAM.
# Triggered by /etc/pam.d/sshd for logins and logouts. It does not report failed
# attempts; use the auth-log watcher for those.
#
# Install:
#   sudo mkdir -p /etc/ntfy-ssh
#   sudo cp ntfy-ssh-notify.conf.example /etc/ntfy-ssh/ntfy-ssh.conf
#   sudo chmod 600 /etc/ntfy-ssh/ntfy-ssh.conf
#   sudo cp ntfy-ssh-notify.sh /usr/local/bin/ntfy-ssh-notify.sh
#   sudo chmod 755 /usr/local/bin/ntfy-ssh-notify.sh
#
# Add to /etc/pam.d/sshd (before any pam_deny lines, keep optional):
#   session optional     pam_exec.so seteuid /usr/local/bin/ntfy-ssh-notify.sh

set -euo pipefail

CONFIG_FILE="/etc/ntfy-ssh/ntfy-ssh.conf"

# Defaults
NTFY_ENDPOINT=""
NTFY_TOPIC=""
NTFY_ACCESS_TOKEN=""
NTFY_LOGIN_PRIORITY="3"
NTFY_LOGOUT_PRIORITY="2"
NTFY_FAILED_PRIORITY="4"

if [[ -r "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  set -a
  source "$CONFIG_FILE"
  set +a
fi

if [[ -z "$NTFY_ENDPOINT" || -z "$NTFY_TOPIC" ]]; then
  # Silently exit if not configured; PAM must not block logins.
  exit 0
fi

# Trim trailing slash
NTFY_ENDPOINT="${NTFY_ENDPOINT%/}"
URL="${NTFY_ENDPOINT}/${NTFY_TOPIC}"

USER="${PAM_USER:-unknown}"
RHOST="${PAM_RHOST:-unknown}"
RUSER="${PAM_RUSER:-}"
SERVICE="${PAM_SERVICE:-unknown}"
TTY="${PAM_TTY:-unknown}"
TYPE="${PAM_TYPE:-unknown}"

HOSTNAME="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"
TIMESTAMP="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# Build notification based on PAM type
case "$TYPE" in
  open_session)
    TITLE="SSH login: ${HOSTNAME}"
    MESSAGE="User ${USER} logged in via ${SERVICE} from ${RHOST} at ${TIMESTAMP}"
    TAGS="computer,ssh,login"
    PRIORITY="${NTFY_LOGIN_PRIORITY}"
    ;;
  close_session)
    TITLE="SSH logout: ${HOSTNAME}"
    MESSAGE="User ${USER} logged out from ${SERVICE} (${RHOST}) at ${TIMESTAMP}"
    TAGS="computer,ssh,logout"
    PRIORITY="${NTFY_LOGOUT_PRIORITY}"
    ;;
  *)
    exit 0
    ;;
esac

HEADERS=(-H "Title: ${TITLE}" -H "Tags: ${TAGS}" -H "X-Priority: ${PRIORITY}")
if [[ -n "$NTFY_ACCESS_TOKEN" ]]; then
  HEADERS+=("-H" "Authorization: Bearer ${NTFY_ACCESS_TOKEN}")
fi

# Send notification; never block PAM on failure.
curl --silent --show-error --fail --max-time 10 \
  "${HEADERS[@]}" \
  --data-raw "$MESSAGE" \
  "$URL" >/dev/null 2>&1 || true

exit 0
