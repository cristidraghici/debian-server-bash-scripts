#!/usr/bin/env bash
set -euo pipefail

# Cleanly remove a per-domain deploy companion user created by setup_deploy_user.sh
# along with its home directory, sudoers rule, OpenSSH drop-in, and (when no
# other deploy users remain) the shared ForceCommand wrapper.

DEPLOY_USER=""
KEEP_HOME=false
FORCE=false
DRY_RUN=false
ASSUME_YES=false
TMP_DIR=""

SUDOERS_DIR="${SUDOERS_DIR:-/etc/sudoers.d}"
SSHD_CONFIG_DIR="${SSHD_CONFIG_DIR:-/etc/ssh/sshd_config.d}"
EXEC_WRAPPER_PATH="${EXEC_WRAPPER_PATH:-/usr/local/sbin/virtualmin-deploy-exec}"

cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: remove_deploy_user.sh [OPTIONS]

Remove a per-domain deploy companion user created by setup_deploy_user.sh and
clean up its home directory, sudoers rule, OpenSSH Match User drop-in, and
(when no other deploy users remain) the shared ForceCommand wrapper.

Options:
  -u, --deploy-user <name>  Deploy companion username to remove (interactive picker if omitted)
      --keep-home           Keep the deploy user's home directory instead of deleting it
      --force               Allow removal even if no managed drop-in files are found
      --dry-run             Preview what would be removed without making changes
  -y, --yes                 Non-interactive mode (skip confirmation prompt)
  -h, --help                Show this help message and exit

Examples:
  sudo ./remove_deploy_user.sh
  sudo ./remove_deploy_user.sh -u example.org-deploy -y
  sudo ./remove_deploy_user.sh -u example.org-deploy --dry-run -y
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

warn() {
  echo "Warning: $*" >&2
}

prompt_read() {
  local prompt_text="$1"
  local var_name="$2"
  local tty_input=""
  if [[ -t 0 ]]; then
    read -r -p "$prompt_text" tty_input || tty_input=""
  elif [[ -r /dev/tty ]]; then
    read -r -p "$prompt_text" tty_input </dev/tty || tty_input=""
  else
    die "Non-interactive shell detected. Pass -u/--deploy-user and -y (see --help)."
  fi
  printf -v "$var_name" '%s' "$tty_input"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -u | --deploy-user)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        DEPLOY_USER="$2"
        shift 2
        ;;
      --keep-home)
        KEEP_HOME=true
        shift
        ;;
      --force)
        FORCE=true
        shift
        ;;
      --dry-run)
        DRY_RUN=true
        shift
        ;;
      -y | --yes)
        ASSUME_YES=true
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (use --help for usage)"
        ;;
    esac
  done
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    die "This script must be run as root (try: sudo $0)."
  fi
}

check_dependencies() {
  local util
  for util in userdel sshd; do
    if ! command -v "$util" >/dev/null 2>&1; then
      die "Required utility '$util' is not installed."
    fi
  done
}

sanitize_filename_token() {
  local raw="$1"
  printf '%s' "$raw" | tr -c 'a-zA-Z0-9_-' '_'
}

discover_managed_deploy_users() {
  MANAGED_USERS=()
  local conf_file user
  shopt -s nullglob
  for conf_file in "$SSHD_CONFIG_DIR"/90-deploy-*.conf; do
    user="$(awk '/^[[:space:]]*Match[[:space:]]+User[[:space:]]+/ { print $3; exit }' "$conf_file" 2>/dev/null || true)"
    if [[ -n "$user" ]]; then
      MANAGED_USERS+=("$user")
    fi
  done
  shopt -u nullglob
}

resolve_deploy_user() {
  if [[ -z "$DEPLOY_USER" ]]; then
    if [[ "$ASSUME_YES" == true ]]; then
      die "Non-interactive mode (-y) requires -u/--deploy-user."
    fi

    discover_managed_deploy_users
    if [[ ${#MANAGED_USERS[@]} -eq 0 ]]; then
      die "No managed deploy users found in $SSHD_CONFIG_DIR."
    fi

    echo "Managed deploy users:"
    local i
    for ((i = 0; i < ${#MANAGED_USERS[@]}; i++)); do
      printf '  %d) %s\n' "$((i + 1))" "${MANAGED_USERS[$i]}"
    done

    local selection=""
    prompt_read "Select deploy user to remove [1-${#MANAGED_USERS[@]}]: " selection
    if [[ ! "$selection" =~ ^[0-9]+$ ]] || ((selection < 1 || selection > ${#MANAGED_USERS[@]})); then
      die "Invalid selection '$selection'."
    fi
    DEPLOY_USER="${MANAGED_USERS[$((selection - 1))]}"
  fi

  if [[ "$DEPLOY_USER" == "root" ]]; then
    die "Refusing to remove 'root'."
  fi

  if [[ ! "$DEPLOY_USER" =~ ^[a-z_][a-z0-9._-]{0,31}$ ]]; then
    die "Invalid deploy username '$DEPLOY_USER'."
  fi
}

verify_managed_user() {
  SAFE_TOKEN="$(sanitize_filename_token "$DEPLOY_USER")"
  SSHD_FILE="$SSHD_CONFIG_DIR/90-deploy-${SAFE_TOKEN}.conf"
  SUDOERS_FILE="$SUDOERS_DIR/virtualmin-deploy-${SAFE_TOKEN}"

  if [[ ! -f "$SSHD_FILE" && ! -f "$SUDOERS_FILE" && "$FORCE" == false ]]; then
    die "User '$DEPLOY_USER' does not appear to be managed by setup_deploy_user.sh (no drop-in found). Pass --force to override."
  fi
}

confirm_removal() {
  if [[ "$ASSUME_YES" == true || "$DRY_RUN" == true ]]; then
    return 0
  fi

  local confirm=""
  prompt_read "Remove deploy user '$DEPLOY_USER' and its SSH/sudoers configuration? [y/N]: " confirm
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
  fi
}

reload_sshd() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet ssh.service 2>/dev/null; then
      systemctl reload ssh.service
      return 0
    elif systemctl is-active --quiet sshd.service 2>/dev/null; then
      systemctl reload sshd.service
      return 0
    fi
  fi

  if command -v service >/dev/null 2>&1; then
    service ssh reload 2>/dev/null || service sshd reload 2>/dev/null || true
  fi
}

remove_sshd_dropin() {
  if [[ ! -f "$SSHD_FILE" ]]; then
    echo "OpenSSH drop-in not present (skipped): $SSHD_FILE"
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Would remove OpenSSH drop-in: $SSHD_FILE"
    return 0
  fi

  local backup_file="$TMP_DIR/sshd.bak"
  cp "$SSHD_FILE" "$backup_file"
  rm -f "$SSHD_FILE"

  if ! sshd -t 2>&1; then
    mv -f "$backup_file" "$SSHD_FILE"
    die "OpenSSH configuration validation (sshd -t) failed after removing $SSHD_FILE. Restored file."
  fi

  reload_sshd
  echo "Removed OpenSSH drop-in: $SSHD_FILE"
}

remove_sudoers_file() {
  if [[ ! -f "$SUDOERS_FILE" ]]; then
    echo "Sudoers rule not present (skipped): $SUDOERS_FILE"
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Would remove sudoers rule: $SUDOERS_FILE"
    return 0
  fi

  rm -f "$SUDOERS_FILE"
  echo "Removed sudoers rule: $SUDOERS_FILE"
}

remove_unix_user() {
  if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
    echo "Unix user '$DEPLOY_USER' does not exist (skipped)."
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    if [[ "$KEEP_HOME" == true ]]; then
      echo "[dry-run] Would delete Unix user '$DEPLOY_USER' (keeping home directory)."
    else
      echo "[dry-run] Would delete Unix user '$DEPLOY_USER' and its home directory."
    fi
    return 0
  fi

  if [[ "$KEEP_HOME" == true ]]; then
    userdel "$DEPLOY_USER"
  else
    userdel -r "$DEPLOY_USER"
  fi
  echo "Deleted Unix user '$DEPLOY_USER'."
}

cleanup_wrapper_if_unused() {
  if [[ ! -f "$EXEC_WRAPPER_PATH" ]]; then
    return 0
  fi

  local remaining=()
  shopt -s nullglob
  local f
  for f in "$SSHD_CONFIG_DIR"/90-deploy-*.conf; do
    if [[ "$DRY_RUN" == true && "$f" == "$SSHD_FILE" ]]; then
      continue
    fi
    remaining+=("$f")
  done
  shopt -u nullglob

  if [[ ${#remaining[@]} -eq 0 ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      echo "[dry-run] Would remove unused ForceCommand wrapper: $EXEC_WRAPPER_PATH"
    else
      rm -f "$EXEC_WRAPPER_PATH"
      echo "Removed unused ForceCommand wrapper: $EXEC_WRAPPER_PATH"
    fi
  fi
}

main() {
  parse_args "$@"
  require_root
  check_dependencies

  TMP_DIR="$(mktemp -d)"

  resolve_deploy_user
  verify_managed_user
  confirm_removal
  remove_sshd_dropin
  remove_sudoers_file
  remove_unix_user
  cleanup_wrapper_if_unused

  echo "Cleanup complete for deploy user '$DEPLOY_USER'."
}

main "$@"
