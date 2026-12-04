#!/usr/bin/env bash
set -euo pipefail

# Create or update a per-domain unjailed CI/CD deploy companion user
# (default: <target-user>-deploy) with its own protected ~/.ssh/authorized_keys,
# a scoped sudoers rule (NOPASSWD as <target-user> only, never root), and an
# OpenSSH Match User + ForceCommand wrapper so SSH, rsync, scp, and host PHP
# commands execute transparently as <target-user> while keeping the original
# Virtualmin user inside its Jailkit chroot.

TARGET_DOMAIN=""
TARGET_USER=""
DEPLOY_USER=""
SSH_KEYS=()
SSH_KEY_FILE=""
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
Usage: setup_deploy_user.sh [OPTIONS]

Create (or update) a per-domain unjailed deploy companion user (default:
<target-user>-deploy) that transparently runs SSH commands, rsync, scp, and
host binaries (php, composer, wp, etc.) as that single Virtualmin domain user
without disabling Jailkit for the original domain account.

Options:
  -d, --domain <domain>       Virtualmin domain name to target
  -u, --target-user <user>    Existing Virtualmin domain Unix username to target
      --deploy-user <name>    Custom deploy username (default: <target-user>-deploy)
  -k, --ssh-key <key>         Incoming SSH public key to add (may be passed multiple times)
      --ssh-key-file <file>   Path to a file containing incoming SSH public key(s)
      --dry-run               Preview all changes without modifying the system
  -y, --yes                   Non-interactive mode (accept default <target-user>-deploy name,
                              skip optional prompts)
  -h, --help                  Show this help message and exit

Examples:
  sudo ./setup_deploy_user.sh
  sudo ./setup_deploy_user.sh -d example.org --ssh-key-file ~/.ssh/id_deploy.pub -y
  sudo ./setup_deploy_user.sh -u example.org --deploy-user example-deploy -k "ssh-ed25519 AAAA..." -y
  sudo ./setup_deploy_user.sh -d example.org --dry-run -y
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
    die "Non-interactive shell detected. Pass required values via CLI flags or use -y (see --help)."
  fi
  printf -v "$var_name" '%s' "$tty_input"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d | --domain)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        TARGET_DOMAIN="$2"
        shift 2
        ;;
      -u | --target-user)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        TARGET_USER="$2"
        shift 2
        ;;
      --deploy-user)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        DEPLOY_USER="$2"
        shift 2
        ;;
      -k | --ssh-key)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        SSH_KEYS+=("$2")
        shift 2
        ;;
      --ssh-key-file)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        SSH_KEY_FILE="$2"
        shift 2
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

  if [[ -n "$TARGET_DOMAIN" && -n "$TARGET_USER" ]]; then
    die "Cannot specify both --domain and --target-user."
  fi
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    die "This script must be run as root (try: sudo $0)."
  fi
}

check_dependencies() {
  local util
  for util in useradd passwd getent ssh-keygen visudo sshd; do
    if ! command -v "$util" >/dev/null 2>&1; then
      die "Required utility '$util' is not installed."
    fi
  done

  if [[ -z "$TARGET_USER" ]] && ! command -v virtualmin >/dev/null 2>&1; then
    die "Required utility 'virtualmin' is not installed (or pass -u/--target-user directly)."
  fi
}

sanitize_filename_token() {
  local raw="$1"
  printf '%s' "$raw" | tr -c 'a-zA-Z0-9_-' '_'
}

resolve_target_user() {
  if [[ -n "$TARGET_DOMAIN" ]]; then
    if [[ ! "$TARGET_DOMAIN" =~ ^[a-zA-Z0-9._-]+$ ]]; then
      die "Invalid domain name '$TARGET_DOMAIN'."
    fi
    local resolved=""
    if ! resolved="$(virtualmin list-domains --domain "$TARGET_DOMAIN" --user-only 2>&1)"; then
      die "Failed to look up Virtualmin domain '$TARGET_DOMAIN': $resolved"
    fi
    TARGET_USER="$(printf '%s\n' "$resolved" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | head -n 1 || true)"
    if [[ -z "$TARGET_USER" ]]; then
      die "Virtualmin domain '$TARGET_DOMAIN' not found."
    fi
  elif [[ -z "$TARGET_USER" ]]; then
    if [[ "$ASSUME_YES" == true ]]; then
      die "Non-interactive mode (-y) requires -d/--domain or -u/--target-user."
    fi

    local raw_domains=""
    if ! raw_domains="$(virtualmin list-domains --multiline 2>&1)"; then
      die "Failed to list Virtualmin domains: $raw_domains"
    fi

    local domains=()
    local users=()
    local current_domain=""
    local line
    while IFS= read -r line; do
      if [[ "$line" =~ ^[^[:space:]] ]]; then
        current_domain="${line%%[[:space:]]*}"
      elif [[ "$line" =~ ^[[:space:]]+Username:[[:space:]]*(.+)$ && -n "$current_domain" ]]; then
        domains+=("$current_domain")
        users+=("${BASH_REMATCH[1]}")
        current_domain=""
      fi
    done <<<"$raw_domains"

    if [[ ${#domains[@]} -eq 0 ]]; then
      die "No Virtualmin domains found."
    fi

    echo "Available Virtualmin domains:"
    local i
    for ((i = 0; i < ${#domains[@]}; i++)); do
      printf '  %d) %s (user: %s)\n' "$((i + 1))" "${domains[$i]}" "${users[$i]}"
    done

    local selection=""
    prompt_read "Select domain number [1-${#domains[@]}]: " selection
    if [[ ! "$selection" =~ ^[0-9]+$ ]] || ((selection < 1 || selection > ${#domains[@]})); then
      die "Invalid selection '$selection'."
    fi

    TARGET_DOMAIN="${domains[$((selection - 1))]}"
    TARGET_USER="${users[$((selection - 1))]}"
  fi

  if [[ "$TARGET_USER" == "root" ]]; then
    die "Refusing to create a deploy companion for 'root'."
  fi

  if [[ ! "$TARGET_USER" =~ ^[a-zA-Z0-9._@-]+$ ]]; then
    die "Invalid target username '$TARGET_USER'."
  fi

  if ! getent passwd "$TARGET_USER" >/dev/null 2>&1; then
    die "Target user '$TARGET_USER' does not exist on this system."
  fi
}

resolve_deploy_user() {
  local default_deploy="${TARGET_USER}-deploy"

  if [[ -z "$DEPLOY_USER" ]]; then
    if [[ "$ASSUME_YES" == true ]]; then
      DEPLOY_USER="$default_deploy"
    else
      local entered=""
      prompt_read "Confirm deploy username [${default_deploy}]: " entered
      DEPLOY_USER="${entered:-$default_deploy}"
    fi
  fi

  if [[ "$DEPLOY_USER" == "root" ]]; then
    die "Refusing to use 'root' as the deploy user."
  fi

  if [[ "$DEPLOY_USER" == "$TARGET_USER" ]]; then
    die "Deploy username '$DEPLOY_USER' must be different from target user '$TARGET_USER'."
  fi

  if ((${#DEPLOY_USER} > 32)); then
    die "Deploy username '$DEPLOY_USER' exceeds Linux's 32-character limit (${#DEPLOY_USER} chars). Pass --deploy-user <shorter-name>."
  fi

  if [[ ! "$DEPLOY_USER" =~ ^[a-z_][a-z0-9._-]{0,31}$ ]]; then
    die "Invalid deploy username '$DEPLOY_USER'. Use lowercase letters, digits, '.', '-', or '_' (max 32 chars, starting with a letter or '_')."
  fi
}

validate_cli_ssh_keys() {
  local single_file="$TMP_DIR/precheck_key.pub"
  local line

  if [[ -n "$SSH_KEY_FILE" ]]; then
    [[ -r "$SSH_KEY_FILE" ]] || die "SSH key file '$SSH_KEY_FILE' does not exist or is not readable."
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      if [[ -z "${line//[[:space:]]/}" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
        continue
      fi
      printf '%s\n' "$line" >"$single_file"
      if ! ssh-keygen -lf "$single_file" >/dev/null 2>&1; then
        die "Invalid SSH public key detected: ${line:0:40}..."
      fi
    done <"$SSH_KEY_FILE"
  fi

  if [[ ${#SSH_KEYS[@]} -gt 0 ]]; then
    local key
    for key in "${SSH_KEYS[@]}"; do
      line="${key%$'\r'}"
      if [[ -z "${line//[[:space:]]/}" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
        continue
      fi
      printf '%s\n' "$line" >"$single_file"
      if ! ssh-keygen -lf "$single_file" >/dev/null 2>&1; then
        die "Invalid SSH public key detected: ${line:0:40}..."
      fi
    done
  fi
}

ensure_deploy_user_exists() {
  if id "$DEPLOY_USER" >/dev/null 2>&1; then
    echo "User '$DEPLOY_USER' already exists; reusing existing account."
    if id -nG "$DEPLOY_USER" 2>/dev/null | tr ' ' '\n' | grep -qx 'sudo'; then
      warn "User '$DEPLOY_USER' is a member of the 'sudo' group. Consider using a dedicated account without root sudo privileges."
    fi
  else
    if [[ "$DRY_RUN" == true ]]; then
      echo "[dry-run] Would create unjailed user '$DEPLOY_USER' (locked password, /bin/bash)."
      return 0
    fi
    useradd -m -s /bin/bash -c "CI Deploy for ${TARGET_USER}" "$DEPLOY_USER"
    passwd -l "$DEPLOY_USER" >/dev/null 2>&1
    echo "Created unjailed deploy user '$DEPLOY_USER' (password login disabled)."
  fi
}

resolve_deploy_home() {
  DEPLOY_HOME=""
  DEPLOY_GROUP=""

  local passwd_entry
  passwd_entry="$(getent passwd "$DEPLOY_USER" 2>/dev/null || true)"
  if [[ -z "$passwd_entry" ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      DEPLOY_HOME="/home/$DEPLOY_USER"
      DEPLOY_GROUP="$DEPLOY_USER"
      return 0
    fi
    die "Cannot resolve home directory for user '$DEPLOY_USER'."
  fi

  DEPLOY_HOME="$(printf '%s\n' "$passwd_entry" | cut -d: -f6)"
  DEPLOY_GROUP="$(id -gn "$DEPLOY_USER" 2>/dev/null || echo "$DEPLOY_USER")"

  if [[ -z "$DEPLOY_HOME" || ! -d "$DEPLOY_HOME" ]]; then
    die "Home directory '$DEPLOY_HOME' for user '$DEPLOY_USER' does not exist."
  fi
}

append_line_safely() {
  local target_file="$1"
  local content="$2"
  if [[ -s "$target_file" ]]; then
    local last_char
    last_char="$(tail -c 1 "$target_file" | od -An -tx1 | tr -d ' \n')"
    if [[ "$last_char" != "0a" ]]; then
      printf '\n' >>"$target_file"
    fi
  fi
  printf '%s\n' "$content" >>"$target_file"
}

get_existing_auth_fingerprints() {
  local auth_file="$1"
  local fp_file="$2"
  : >"$fp_file"
  [[ -s "$auth_file" ]] || return 0

  local single_file="$TMP_DIR/existing_key.pub"
  local line fp
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ -z "${line//[[:space:]]/}" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
      continue
    fi
    printf '%s\n' "$line" >"$single_file"
    if fp="$(ssh-keygen -lf "$single_file" 2>/dev/null | awk '{print $2}')"; then
      [[ -n "$fp" ]] && printf '%s\n' "$fp" >>"$fp_file"
    fi
  done <"$auth_file"
}

add_authorized_key_line() {
  local raw_line="$1"
  local auth_file="$2"
  local existing_fps_file="$3"
  local strict="$4"

  local line="${raw_line%$'\r'}"
  if [[ -z "${line//[[:space:]]/}" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
    return 0
  fi

  local single_file="$TMP_DIR/candidate_key.pub"
  printf '%s\n' "$line" >"$single_file"

  local fp_line
  if ! fp_line="$(ssh-keygen -lf "$single_file" 2>/dev/null)"; then
    if [[ "$strict" == true ]]; then
      die "Invalid SSH public key detected: ${line:0:40}..."
    else
      warn "Invalid SSH public key: ${line:0:40}..."
      return 1
    fi
  fi

  local fp
  fp="$(printf '%s\n' "$fp_line" | awk '{print $2}')"
  if [[ -n "$fp" ]] && grep -qxF "$fp" "$existing_fps_file" 2>/dev/null; then
    echo "Key already present in authorized_keys (skipped): $fp_line"
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Would add SSH public key: $fp_line"
    [[ -n "$fp" ]] && printf '%s\n' "$fp" >>"$existing_fps_file"
    return 0
  fi

  append_line_safely "$auth_file" "$line"
  [[ -n "$fp" ]] && printf '%s\n' "$fp" >>"$existing_fps_file"
  echo "Added SSH public key: $fp_line"
  return 0
}

configure_ssh_keys() {
  local ssh_dir="$DEPLOY_HOME/.ssh"
  local auth_file="$ssh_dir/authorized_keys"

  if [[ "$DRY_RUN" == false ]]; then
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    chown "$DEPLOY_USER:$DEPLOY_GROUP" "$ssh_dir"
    if [[ ! -f "$auth_file" ]]; then
      (
        umask 077
        : >"$auth_file"
      )
    fi
    chmod 600 "$auth_file"
    chown "$DEPLOY_USER:$DEPLOY_GROUP" "$auth_file"
  fi

  local existing_fps_file="$TMP_DIR/existing_fps.txt"
  if [[ -f "$auth_file" ]]; then
    get_existing_auth_fingerprints "$auth_file" "$existing_fps_file"
  else
    : >"$existing_fps_file"
  fi

  local has_cli_keys=false

  if [[ -n "$SSH_KEY_FILE" ]]; then
    [[ -r "$SSH_KEY_FILE" ]] || die "SSH key file '$SSH_KEY_FILE' does not exist or is not readable."
    has_cli_keys=true
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
      add_authorized_key_line "$line" "$auth_file" "$existing_fps_file" true
    done <"$SSH_KEY_FILE"
  fi

  if [[ ${#SSH_KEYS[@]} -gt 0 ]]; then
    has_cli_keys=true
    local key
    for key in "${SSH_KEYS[@]}"; do
      add_authorized_key_line "$key" "$auth_file" "$existing_fps_file" true
    done
  fi

  if [[ "$has_cli_keys" == false && "$ASSUME_YES" == false ]]; then
    local confirm=""
    prompt_read "Add an SSH public key for '$DEPLOY_USER'? [y/N]: " confirm
    while [[ "$confirm" =~ ^[Yy]$ ]]; do
      local pasted_key=""
      prompt_read "Paste the SSH public key (single line, or empty to cancel): " pasted_key
      if [[ -z "${pasted_key//[[:space:]]/}" ]]; then
        echo "No key entered; skipping."
        break
      fi
      add_authorized_key_line "$pasted_key" "$auth_file" "$existing_fps_file" false || true
      prompt_read "Add another SSH public key? [y/N]: " confirm
    done
  fi

  if [[ "$DRY_RUN" == false ]]; then
    chmod 600 "$auth_file"
    chown "$DEPLOY_USER:$DEPLOY_GROUP" "$auth_file"
  fi
}

install_exec_wrapper() {
  local wrapper_tmp="$TMP_DIR/virtualmin-deploy-exec"
  cat >"$wrapper_tmp" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Managed by setup_deploy_user.sh — do not edit manually.
# Invoked by OpenSSH ForceCommand for per-domain deploy companion users.

target_user="${1:-}"
if [[ -z "$target_user" || "$target_user" == "root" ]]; then
  echo "Error: invalid target user." >&2
  exit 1
fi

if [[ -n "${SSH_ORIGINAL_COMMAND:-}" ]]; then
  exec /usr/bin/sudo -n -H -u "$target_user" -- /bin/bash -c "$SSH_ORIGINAL_COMMAND"
else
  exec /usr/bin/sudo -n -H -u "$target_user" -- /bin/bash -l
fi
EOF

  if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Would install ForceCommand wrapper at $EXEC_WRAPPER_PATH"
    return 0
  fi

  mkdir -p "$(dirname "$EXEC_WRAPPER_PATH")"
  chmod 755 "$wrapper_tmp"
  mv -f "$wrapper_tmp" "$EXEC_WRAPPER_PATH"
  chmod 755 "$EXEC_WRAPPER_PATH"
  echo "Installed ForceCommand wrapper: $EXEC_WRAPPER_PATH"
}

write_sudoers_file() {
  local safe_token
  safe_token="$(sanitize_filename_token "$DEPLOY_USER")"
  local sudoers_file="$SUDOERS_DIR/virtualmin-deploy-$safe_token"
  local tmp_sudoers="$TMP_DIR/sudoers.tmp"

  cat >"$tmp_sudoers" <<EOF
# Managed by setup_deploy_user.sh — do not edit manually.
# Grants '${DEPLOY_USER}' passwordless sudo as '${TARGET_USER}' only (never root).
${DEPLOY_USER} ALL=(${TARGET_USER}) NOPASSWD: ALL
EOF

  if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Would write $sudoers_file:"
    sed 's/^/  /' "$tmp_sudoers"
    return 0
  fi

  if ! visudo -cf "$tmp_sudoers" >/dev/null 2>&1; then
    die "Generated sudoers file failed validation (visudo -cf). Aborting without modifying $sudoers_file."
  fi

  mkdir -p "$SUDOERS_DIR"
  chmod 440 "$tmp_sudoers"
  mv -f "$tmp_sudoers" "$sudoers_file"
  chmod 440 "$sudoers_file"
  echo "Updated sudoers rule: $sudoers_file"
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

write_sshd_dropin() {
  local safe_token
  safe_token="$(sanitize_filename_token "$DEPLOY_USER")"
  local sshd_file="$SSHD_CONFIG_DIR/90-deploy-${safe_token}.conf"
  local tmp_sshd="$TMP_DIR/sshd.tmp"

  cat >"$tmp_sshd" <<EOF
# Managed by setup_deploy_user.sh — do not edit manually.
# Target domain user: ${TARGET_USER}
Match User ${DEPLOY_USER}
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AllowTcpForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    ForceCommand ${EXEC_WRAPPER_PATH} ${TARGET_USER}
EOF

  if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Would write $sshd_file:"
    sed 's/^/  /' "$tmp_sshd"
    return 0
  fi

  mkdir -p "$SSHD_CONFIG_DIR"

  local backup_file=""
  if [[ -f "$sshd_file" ]]; then
    backup_file="$TMP_DIR/sshd.bak"
    cp "$sshd_file" "$backup_file"
  fi

  chmod 644 "$tmp_sshd"
  mv -f "$tmp_sshd" "$sshd_file"
  chmod 644 "$sshd_file"

  if ! sshd -t 2>&1; then
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
      mv -f "$backup_file" "$sshd_file"
    else
      rm -f "$sshd_file"
    fi
    die "OpenSSH configuration validation (sshd -t) failed. Rolled back $sshd_file."
  fi

  reload_sshd
  echo "Configured OpenSSH drop-in: $sshd_file"
}

print_usage_summary() {
  cat <<EOF

Per-domain deploy user '${DEPLOY_USER}' is ready (maps to unjailed '${TARGET_USER}').
In GitHub Actions, connect as '${DEPLOY_USER}' directly—no 'sudo' prefix needed:
  ssh -p "\$DEPLOY_PORT" "${DEPLOY_USER}@\$DEPLOY_HOST" \\
    "cd '/home/${TARGET_USER}/domains/<your-domain>/api' && php bin/console.php migrate"
EOF
}

main() {
  parse_args "$@"
  require_root
  check_dependencies

  TMP_DIR="$(mktemp -d)"

  resolve_target_user
  resolve_deploy_user
  validate_cli_ssh_keys
  ensure_deploy_user_exists
  resolve_deploy_home
  configure_ssh_keys
  install_exec_wrapper
  write_sudoers_file
  write_sshd_dropin
  print_usage_summary
}

main "$@"
