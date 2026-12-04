#!/usr/bin/env bash
set -euo pipefail

# Securely configure SSH access for a user:
# - Creates ~/.ssh (700) and ~/.ssh/authorized_keys (600) with proper ownership
# - Warns if $HOME is group/world-writable (OpenSSH StrictModes)
# - Displays existing authorized_keys (numbered lines + fingerprints)
# - Prompts to add validated, deduplicated incoming SSH public keys
# - Prompts to add outgoing remote hosts to ~/.ssh/known_hosts (hashed, 600)
# - Prompts to generate a new secure ed25519 (-a 100) SSH keypair

TARGET_USER=""
SSH_KEYS=()
SSH_KEY_FILE=""
KNOWN_HOSTS=()
GENERATE_KEY="ask"
KEY_NAME="id_ed25519"
KEY_COMMENT=""
EMPTY_PASSPHRASE=false
ASSUME_YES=false
TMP_DIR=""

cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: setup_ssh_access.sh [OPTIONS]

Securely configure SSH access for the current user (or another user via -u
when run as root): sets up ~/.ssh and ~/.ssh/authorized_keys with strict
permissions, displays existing keys, adds validated incoming public keys,
adds outgoing remote hosts to ~/.ssh/known_hosts, and optionally generates a
new ed25519 SSH keypair.

Options:
  -u, --user <name>           Target user (defaults to current user; other users require root)
  -k, --ssh-key <key>         Incoming SSH public key to add (may be passed multiple times)
      --ssh-key-file <file>   Path to a file containing incoming SSH public key(s)
      --known-host <host[:p]> Remote host (optional :port) to scan and add to known_hosts
                              (may be passed multiple times)
      --generate-key          Generate a new ed25519 SSH keypair
      --no-generate-key       Skip generating a new SSH keypair
      --key-name <name>       Filename for generated key inside ~/.ssh (default: id_ed25519)
      --key-comment <text>    Comment for generated key (default: <user>@<hostname>)
      --empty-passphrase      Create generated key with an empty passphrase
  -y, --yes                   Non-interactive mode (skip optional prompts, auto-accept known hosts)
  -h, --help                  Show this help message and exit

Examples:
  ./setup_ssh_access.sh
  sudo ./setup_ssh_access.sh -u deploy
  sudo ./setup_ssh_access.sh -u deploy --ssh-key-file ~/.ssh/id_ed25519.pub --known-host github.com -y
  ./setup_ssh_access.sh --generate-key --key-name id_deploy --empty-passphrase -y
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
      -u | --user)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        TARGET_USER="$2"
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
      --known-host)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        KNOWN_HOSTS+=("$2")
        shift 2
        ;;
      --generate-key)
        if [[ "$GENERATE_KEY" == "no" ]]; then
          die "Cannot specify both --generate-key and --no-generate-key."
        fi
        GENERATE_KEY="yes"
        shift
        ;;
      --no-generate-key)
        if [[ "$GENERATE_KEY" == "yes" ]]; then
          die "Cannot specify both --generate-key and --no-generate-key."
        fi
        GENERATE_KEY="no"
        shift
        ;;
      --key-name)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        KEY_NAME="$2"
        shift 2
        ;;
      --key-comment)
        [[ $# -ge 2 ]] || die "Option $1 requires a value."
        KEY_COMMENT="$2"
        shift 2
        ;;
      --empty-passphrase)
        EMPTY_PASSPHRASE=true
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

check_dependencies() {
  if ! command -v ssh-keygen >/dev/null 2>&1; then
    die "Required utility 'ssh-keygen' is not installed (install openssh-client)."
  fi
}

validate_key_name() {
  local name="$1"
  if [[ -z "$name" || "$name" == "." || "$name" == ".." || ! "$name" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    return 1
  fi
  return 0
}

resolve_target_user() {
  local current_uid current_user
  current_uid="$(id -u)"
  current_user="$(id -un)"

  if [[ -z "$TARGET_USER" ]]; then
    TARGET_USER="$current_user"
  else
    if [[ ! "$TARGET_USER" =~ ^[a-zA-Z0-9._@-]+$ ]]; then
      die "Invalid username '$TARGET_USER'."
    fi
    if [[ "$TARGET_USER" != "$current_user" && "$current_uid" -ne 0 ]]; then
      die "Targeting another user ('$TARGET_USER') requires root privileges (run with sudo)."
    fi
  fi

  TARGET_HOME=""
  if [[ "$TARGET_USER" == "$current_user" && -n "${HOME:-}" ]]; then
    TARGET_HOME="$HOME"
  elif command -v getent >/dev/null 2>&1; then
    local passwd_entry
    passwd_entry="$(getent passwd "$TARGET_USER" 2>/dev/null || true)"
    if [[ -z "$passwd_entry" ]]; then
      die "User '$TARGET_USER' does not exist."
    fi
    TARGET_HOME="$(printf '%s\n' "$passwd_entry" | cut -d: -f6)"
  else
    die "Cannot resolve home directory for user '$TARGET_USER' (getent not available)."
  fi

  if [[ -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
    die "Home directory '$TARGET_HOME' for user '$TARGET_USER' does not exist."
  fi

  if [[ "$TARGET_USER" == "$current_user" ]]; then
    TARGET_GROUP="$(id -gn 2>/dev/null || echo "$TARGET_USER")"
  else
    TARGET_GROUP="$(id -gn "$TARGET_USER" 2>/dev/null || echo "$TARGET_USER")"
  fi

  IS_ROOT=false
  if [[ "$current_uid" -eq 0 ]]; then
    IS_ROOT=true
  fi
}

fix_ownership() {
  if [[ "$IS_ROOT" == true ]]; then
    chown "$TARGET_USER:$TARGET_GROUP" "$@"
  fi
}

get_octal_perms() {
  local path="$1"
  local perms=""
  if perms="$(stat -c '%a' "$path" 2>/dev/null)"; then
    printf '%s\n' "$perms"
    return 0
  fi
  if perms="$(stat -f '%Lp' "$path" 2>/dev/null)"; then
    printf '%s\n' "$perms"
    return 0
  fi
  return 1
}

check_home_strict_modes() {
  local perms
  perms="$(get_octal_perms "$TARGET_HOME" || true)"
  if [[ -z "$perms" || ! "$perms" =~ ^[0-7]+$ ]]; then
    return 0
  fi

  local mode_val=$((8#$perms))
  if (((mode_val & 0022) != 0)); then
    warn "Home directory '$TARGET_HOME' has permissions $perms (group/world-writable)."
    warn "OpenSSH StrictModes may refuse public key login. Fix with: chmod go-w \"$TARGET_HOME\""
  fi
}

ensure_ssh_dir_and_authorized_keys() {
  SSH_DIR="$TARGET_HOME/.ssh"
  AUTH_KEYS_FILE="$SSH_DIR/authorized_keys"
  KNOWN_HOSTS_FILE="$SSH_DIR/known_hosts"

  if [[ ! -d "$SSH_DIR" ]]; then
    mkdir -p "$SSH_DIR"
    echo "Created SSH directory: $SSH_DIR"
  fi
  chmod 700 "$SSH_DIR"
  fix_ownership "$SSH_DIR"

  if [[ ! -f "$AUTH_KEYS_FILE" ]]; then
    (
      umask 077
      : >"$AUTH_KEYS_FILE"
    )
    chmod 600 "$AUTH_KEYS_FILE"
    fix_ownership "$AUTH_KEYS_FILE"
    echo "Created $AUTH_KEYS_FILE with permissions 600."
  else
    chmod 600 "$AUTH_KEYS_FILE"
    fix_ownership "$AUTH_KEYS_FILE"
    show_authorized_keys
  fi
}

show_authorized_keys() {
  if [[ ! -s "$AUTH_KEYS_FILE" ]]; then
    echo "Existing $AUTH_KEYS_FILE is currently empty (permissions set to 600)."
    return 0
  fi

  echo "Existing contents of $AUTH_KEYS_FILE:"
  local line_num=0
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_num=$((line_num + 1))
    printf '  %d: %s\n' "$line_num" "$line"
  done <"$AUTH_KEYS_FILE"

  echo "Fingerprints:"
  local fp_output=""
  if fp_output="$(ssh-keygen -lf "$AUTH_KEYS_FILE" 2>/dev/null)"; then
    while IFS= read -r line; do
      printf '  %s\n' "$line"
    done <<<"$fp_output"
  else
    # Fall back to per-line fingerprinting so one malformed line doesn't hide valid keys
    local single_file="$TMP_DIR/inspect_key.pub"
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      if [[ -z "${line//[[:space:]]/}" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
        continue
      fi
      printf '%s\n' "$line" >"$single_file"
      if fp_output="$(ssh-keygen -lf "$single_file" 2>/dev/null)"; then
        printf '  %s\n' "$fp_output"
      else
        printf '  [invalid key] %s...\n' "${line:0:40}"
      fi
    done <"$AUTH_KEYS_FILE"
  fi
}

get_existing_auth_fingerprints() {
  local fp_file="$1"
  : >"$fp_file"
  [[ -s "$AUTH_KEYS_FILE" ]] || return 0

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
  done <"$AUTH_KEYS_FILE"
}

append_line_safely() {
  local target_file="$1"
  local content="$2"
  # Ensure existing non-empty file ends with a newline before appending
  if [[ -s "$target_file" ]]; then
    local last_char
    last_char="$(tail -c 1 "$target_file" | od -An -tx1 | tr -d ' \n')"
    if [[ "$last_char" != "0a" ]]; then
      printf '\n' >>"$target_file"
    fi
  fi
  printf '%s\n' "$content" >>"$target_file"
}

add_authorized_key_line() {
  local raw_line="$1"
  local existing_fps_file="$2"
  local strict="$3"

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

  append_line_safely "$AUTH_KEYS_FILE" "$line"
  [[ -n "$fp" ]] && printf '%s\n' "$fp" >>"$existing_fps_file"
  echo "Added SSH public key: $fp_line"
  return 0
}

configure_authorized_keys() {
  local existing_fps_file="$TMP_DIR/existing_fps.txt"
  get_existing_auth_fingerprints "$existing_fps_file"

  local has_cli_keys=false

  if [[ -n "$SSH_KEY_FILE" ]]; then
    [[ -r "$SSH_KEY_FILE" ]] || die "SSH key file '$SSH_KEY_FILE' does not exist or is not readable."
    has_cli_keys=true
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
      add_authorized_key_line "$line" "$existing_fps_file" true
    done <"$SSH_KEY_FILE"
  fi

  if [[ ${#SSH_KEYS[@]} -gt 0 ]]; then
    has_cli_keys=true
    local key
    for key in "${SSH_KEYS[@]}"; do
      add_authorized_key_line "$key" "$existing_fps_file" true
    done
  fi

  if [[ "$has_cli_keys" == false && "$ASSUME_YES" == false ]]; then
    local confirm=""
    prompt_read "Add an incoming SSH public key to authorized_keys? [y/N]: " confirm
    while [[ "$confirm" =~ ^[Yy]$ ]]; do
      local pasted_key=""
      prompt_read "Paste the SSH public key (single line, or empty to cancel): " pasted_key
      if [[ -z "${pasted_key//[[:space:]]/}" ]]; then
        echo "No key entered; skipping."
        break
      fi
      add_authorized_key_line "$pasted_key" "$existing_fps_file" false || true
      prompt_read "Add another SSH public key? [y/N]: " confirm
    done
  fi

  chmod 600 "$AUTH_KEYS_FILE"
  fix_ownership "$AUTH_KEYS_FILE"
}

parse_host_spec() {
  local spec="$1"
  PARSED_HOST=""
  PARSED_PORT=""

  # Support [host]:port, host:port, or host
  if [[ "$spec" =~ ^\[([a-zA-Z0-9._-]+)\]:([0-9]+)$ ]]; then
    PARSED_HOST="${BASH_REMATCH[1]}"
    PARSED_PORT="${BASH_REMATCH[2]}"
  elif [[ "$spec" =~ ^([a-zA-Z0-9._-]+):([0-9]+)$ ]]; then
    PARSED_HOST="${BASH_REMATCH[1]}"
    PARSED_PORT="${BASH_REMATCH[2]}"
  elif [[ "$spec" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    PARSED_HOST="$spec"
    PARSED_PORT=""
  else
    return 1
  fi

  if [[ -n "$PARSED_PORT" ]]; then
    if ((PARSED_PORT < 1 || PARSED_PORT > 65535)); then
      return 1
    fi
  fi
  return 0
}

add_known_host_entry() {
  local spec="$1"
  local strict="$2"

  if ! command -v ssh-keyscan >/dev/null 2>&1; then
    if [[ "$strict" == true ]]; then
      die "Required utility 'ssh-keyscan' is not installed (install openssh-client)."
    else
      warn "Utility 'ssh-keyscan' is not installed; cannot scan hosts."
      return 1
    fi
  fi

  if ! parse_host_spec "$spec"; then
    if [[ "$strict" == true ]]; then
      die "Invalid host specification '$spec'. Expected hostname or hostname:port."
    else
      warn "Invalid host specification '$spec'. Expected hostname or hostname:port."
      return 1
    fi
  fi

  local scan_file="$TMP_DIR/keyscan.out"
  local keyscan_args=(-H -T 5)
  if [[ -n "$PARSED_PORT" ]]; then
    keyscan_args+=(-p "$PARSED_PORT")
  fi

  if ! ssh-keyscan "${keyscan_args[@]}" "$PARSED_HOST" >"$scan_file" 2>/dev/null || [[ ! -s "$scan_file" ]]; then
    if [[ "$strict" == true ]]; then
      die "Failed to fetch SSH host keys from '$spec'."
    else
      warn "Failed to fetch SSH host keys from '$spec'."
      return 1
    fi
  fi

  echo "Fetched host key fingerprints for '$spec':"
  local fp_output=""
  if fp_output="$(ssh-keygen -lf "$scan_file" 2>/dev/null)"; then
    while IFS= read -r line; do
      printf '  %s\n' "$line"
    done <<<"$fp_output"
  fi

  if [[ "$ASSUME_YES" == false ]]; then
    local confirm=""
    prompt_read "Trust these host key(s) and add to $KNOWN_HOSTS_FILE? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
      echo "Skipped adding '$spec' to known_hosts."
      return 0
    fi
  fi

  if [[ ! -f "$KNOWN_HOSTS_FILE" ]]; then
    (
      umask 077
      : >"$KNOWN_HOSTS_FILE"
    )
  fi

  local added_count=0
  local skipped_count=0
  local line key_sig
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ -z "${line//[[:space:]]/}" ]] || [[ "$line" =~ ^[[:space:]]*# ]]; then
      continue
    fi
    # Deduplicate by key type + base64 key material (works even with -H random salts)
    key_sig="$(printf '%s\n' "$line" | awk '{print $2 " " $3}')"
    if [[ -n "$key_sig" ]] && awk '{print $2 " " $3}' "$KNOWN_HOSTS_FILE" | grep -qxF "$key_sig" 2>/dev/null; then
      skipped_count=$((skipped_count + 1))
      continue
    fi
    append_line_safely "$KNOWN_HOSTS_FILE" "$line"
    added_count=$((added_count + 1))
  done <"$scan_file"

  chmod 600 "$KNOWN_HOSTS_FILE"
  fix_ownership "$KNOWN_HOSTS_FILE"

  echo "Added $added_count host key(s) for '$spec' to $KNOWN_HOSTS_FILE ($skipped_count already present)."
  return 0
}

configure_known_hosts() {
  if [[ ${#KNOWN_HOSTS[@]} -gt 0 ]]; then
    local spec
    for spec in "${KNOWN_HOSTS[@]}"; do
      add_known_host_entry "$spec" true
    done
    return 0
  fi

  if [[ "$ASSUME_YES" == false ]]; then
    local confirm=""
    prompt_read "Add a remote host to known_hosts? [y/N]: " confirm
    while [[ "$confirm" =~ ^[Yy]$ ]]; do
      local host_spec=""
      prompt_read "Enter remote hostname (or host:port, e.g. github.com): " host_spec
      if [[ -z "${host_spec//[[:space:]]/}" ]]; then
        echo "No hostname entered; skipping."
        break
      fi
      add_known_host_entry "$host_spec" false || true
      prompt_read "Add another remote host to known_hosts? [y/N]: " confirm
    done
  fi
}

generate_ssh_keypair() {
  local should_generate=false
  case "$GENERATE_KEY" in
    yes)
      should_generate=true
      ;;
    no)
      should_generate=false
      ;;
    ask)
      if [[ "$ASSUME_YES" == false ]]; then
        local confirm=""
        prompt_read "Generate a new secure SSH keypair (ed25519)? [y/N]: " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
          should_generate=true
        fi
      fi
      ;;
  esac

  if [[ "$should_generate" == false ]]; then
    return 0
  fi

  if ! validate_key_name "$KEY_NAME"; then
    die "Invalid key filename '$KEY_NAME'. Use only letters, digits, '.', '-', or '_'."
  fi

  local key_path="$SSH_DIR/$KEY_NAME"
  while [[ -e "$key_path" || -e "${key_path}.pub" ]]; do
    if [[ "$ASSUME_YES" == true ]]; then
      die "Key '$key_path' already exists. Pass --key-name with a different filename."
    fi
    warn "Key '$key_path' already exists (refusing to overwrite)."
    local new_name=""
    prompt_read "Enter a different key filename (or empty to cancel): " new_name
    if [[ -z "${new_name//[[:space:]]/}" ]]; then
      echo "Key generation cancelled."
      return 0
    fi
    if ! validate_key_name "$new_name"; then
      warn "Invalid key filename '$new_name'. Use only letters, digits, '.', '-', or '_'."
      continue
    fi
    KEY_NAME="$new_name"
    key_path="$SSH_DIR/$KEY_NAME"
  done

  if [[ -z "$KEY_COMMENT" ]]; then
    local host_label
    host_label="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "localhost")"
    KEY_COMMENT="${TARGET_USER}@${host_label}"
  fi

  local keygen_args=(-t ed25519 -a 100 -C "$KEY_COMMENT" -f "$key_path")
  if [[ "$EMPTY_PASSPHRASE" == true ]]; then
    keygen_args+=(-N "")
    ssh-keygen "${keygen_args[@]}"
  elif [[ "$ASSUME_YES" == true ]]; then
    die "Non-interactive key generation requires --empty-passphrase."
  elif [[ -t 0 ]]; then
    ssh-keygen "${keygen_args[@]}"
  elif [[ -r /dev/tty ]]; then
    ssh-keygen "${keygen_args[@]}" </dev/tty
  else
    die "Non-interactive shell detected. Pass --empty-passphrase with --generate-key."
  fi

  chmod 600 "$key_path"
  chmod 644 "${key_path}.pub"
  fix_ownership "$key_path" "${key_path}.pub"

  echo "Generated new ed25519 SSH keypair: $key_path"
  echo "Public key (${key_path}.pub):"
  cat "${key_path}.pub"
  echo "Fingerprint:"
  ssh-keygen -lf "${key_path}.pub"
}

main() {
  parse_args "$@"
  check_dependencies
  resolve_target_user

  TMP_DIR="$(mktemp -d)"

  check_home_strict_modes
  ensure_ssh_dir_and_authorized_keys
  configure_authorized_keys
  configure_known_hosts
  generate_ssh_keypair

  echo "SSH access setup complete for user '$TARGET_USER'."
}

main "$@"
