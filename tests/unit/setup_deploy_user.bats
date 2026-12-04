#!/usr/bin/env bats

bats_require_minimum_version 1.5.0
load test_helper

setup() {
  setup_test_env

  export SUDOERS_DIR="$TEST_TMP/sudoers.d"
  export SSHD_CONFIG_DIR="$TEST_TMP/sshd_config.d"
  export EXEC_WRAPPER_PATH="$TEST_TMP/sbin/virtualmin-deploy-exec"
  export CREATED_USERS_FILE="$TEST_TMP/created_users.state"

  mkdir -p "$SUDOERS_DIR" "$SSHD_CONFIG_DIR" "$(dirname "$EXEC_WRAPPER_PATH")"
  cat >"$CREATED_USERS_FILE" <<'EOF'
example.org
example
EOF

  create_mock id '
if [[ "${1:-}" == "-u" ]]; then
  echo "0"
  exit 0
elif [[ "${1:-}" == "-un" ]]; then
  echo "root"
  exit 0
elif [[ "${1:-}" == "-gn" ]]; then
  echo "${2:-deploy}"
  exit 0
elif [[ "${1:-}" == "-nG" ]]; then
  echo "${2:-deploy}"
  exit 0
elif [[ -n "${1:-}" ]]; then
  grep -qxF "$1" "$CREATED_USERS_FILE" 2>/dev/null && exit 0
  exit 1
fi
exit 1
'

  create_mock useradd '
echo "useradd $*" >>"$MOCK_LOG"
user="${!#}"
echo "$user" >>"$CREATED_USERS_FILE"
mkdir -p "$TEST_TMP/home_$user"
'

  create_mock passwd 'echo "passwd $*" >>"$MOCK_LOG"'

  create_mock getent '
if [[ "$1" == "passwd" ]]; then
  if grep -qxF "$2" "$CREATED_USERS_FILE" 2>/dev/null; then
    echo "$2:x:1005:1005::${TEST_TMP}/home_$2:/bin/bash"
    exit 0
  fi
  exit 2
fi
exit 2
'

  create_mock chown 'echo "chown $*" >>"$MOCK_LOG"'

  create_mock virtualmin '
echo "virtualmin $*" >>"$MOCK_LOG"
if [[ "$1" == "list-domains" && "$2" == "--domain" && "$4" == "--user-only" ]]; then
  case "$3" in
    example.org) echo "example.org" ;;
    example.com) echo "example" ;;
    *) exit 0 ;;
  esac
  exit 0
fi
if [[ "$1" == "list-domains" && "$2" == "--multiline" ]]; then
  cat <<VMIN
example.org
    Username: example.org
example.com
    Username: example
VMIN
  exit 0
fi
exit 1
'

  create_mock visudo '
echo "visudo $*" >>"$MOCK_LOG"
if [[ "${FAIL_VISUDO:-false}" == "true" ]]; then
  echo "syntax error" >&2
  exit 1
fi
exit 0
'

  create_mock sshd '
echo "sshd $*" >>"$MOCK_LOG"
if [[ "${FAIL_SSHD:-false}" == "true" ]]; then
  echo "sshd config error" >&2
  exit 1
fi
exit 0
'

  create_mock systemctl '
echo "systemctl $*" >>"$MOCK_LOG"
if [[ "$1" == "is-active" && "$3" == "ssh.service" ]]; then
  exit 0
fi
exit 0
'
}

teardown() {
  teardown_test_env
}

@test "setup_deploy_user rejects root as target user" {
  run bash "$REPO_ROOT/setup_deploy_user.sh" -u root -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"root"* ]]
}

@test "setup_deploy_user rejects passing both --domain and --target-user" {
  run bash "$REPO_ROOT/setup_deploy_user.sh" -d example.org -u example.org -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot specify both"* ]]
}

@test "setup_deploy_user rejects non-interactive mode without domain or target-user" {
  run bash "$REPO_ROOT/setup_deploy_user.sh" -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires -d/--domain or -u/--target-user"* ]]
}

@test "setup_deploy_user rejects deploy username exceeding 32 chars" {
  echo "this-is-a-very-long-domain-name" >>"$CREATED_USERS_FILE"
  run bash "$REPO_ROOT/setup_deploy_user.sh" -u "this-is-a-very-long-domain-name" -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"32-character limit"* ]]
}

@test "setup_deploy_user rejects invalid SSH key before creating user" {
  run bash "$REPO_ROOT/setup_deploy_user.sh" -d example.org --ssh-key "not-a-valid-key" -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid SSH public key"* ]]
  run ! grep -qxF "example.org-deploy" "$CREATED_USERS_FILE"
}

@test "setup_deploy_user creates <user>-deploy companion from --domain with sudoers, sshd drop-in, wrapper, and deduplicated key" {
  local key_file="$TEST_TMP/id_ed25519"
  ssh-keygen -q -t ed25519 -N "" -f "$key_file"

  run bash "$REPO_ROOT/setup_deploy_user.sh" -d example.org --ssh-key-file "${key_file}.pub" -y
  [ "$status" -eq 0 ]

  grep -qxF "example.org-deploy" "$CREATED_USERS_FILE"
  grep -qF "useradd -m -s /bin/bash -c CI Deploy for example.org example.org-deploy" "$MOCK_LOG"
  grep -qF "passwd -l example.org-deploy" "$MOCK_LOG"

  local auth_file="$TEST_TMP/home_example.org-deploy/.ssh/authorized_keys"
  [ -s "$auth_file" ]
  [ "$(wc -l <"$auth_file" | tr -d ' ')" -eq 1 ]

  # Sudoers filename sanitizes dot to underscore
  local sudoers_file="$SUDOERS_DIR/virtualmin-deploy-example_org-deploy"
  [ -f "$sudoers_file" ]
  grep -qF "example.org-deploy ALL=(example.org) NOPASSWD: ALL" "$sudoers_file"

  # OpenSSH drop-in configures Match User + hardened forwarding + ForceCommand
  local sshd_file="$SSHD_CONFIG_DIR/90-deploy-example_org-deploy.conf"
  [ -f "$sshd_file" ]
  grep -qF "Match User example.org-deploy" "$sshd_file"
  grep -qF "AllowTcpForwarding no" "$sshd_file"
  grep -qF "ForceCommand $EXEC_WRAPPER_PATH example.org" "$sshd_file"
  [ -x "$EXEC_WRAPPER_PATH" ]
  grep -qF "systemctl reload ssh.service" "$MOCK_LOG"

  # Idempotent re-run reuses account and skips duplicate key
  run bash "$REPO_ROOT/setup_deploy_user.sh" -d example.org --ssh-key-file "${key_file}.pub" -y
  [ "$status" -eq 0 ]
  [[ "$output" == *"reusing existing account"* ]]
  [[ "$output" == *"already present in authorized_keys (skipped)"* ]]
  [ "$(wc -l <"$auth_file" | tr -d ' ')" -eq 1 ]
}

@test "setup_deploy_user supports custom --deploy-user override with -u/--target-user" {
  run bash "$REPO_ROOT/setup_deploy_user.sh" -u example.org --deploy-user example-deploy -y
  [ "$status" -eq 0 ]
  grep -qxF "example-deploy" "$CREATED_USERS_FILE"
  grep -qF "example-deploy ALL=(example.org) NOPASSWD: ALL" "$SUDOERS_DIR/virtualmin-deploy-example-deploy"
  grep -qF "Match User example-deploy" "$SSHD_CONFIG_DIR/90-deploy-example-deploy.conf"
}

@test "setup_deploy_user --dry-run makes no changes" {
  run bash "$REPO_ROOT/setup_deploy_user.sh" -d example.com --dry-run -y
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would create unjailed user 'example-deploy'"* ]]
  [[ "$output" == *"example-deploy ALL=(example) NOPASSWD: ALL"* ]]
  run ! grep -qxF "example-deploy" "$CREATED_USERS_FILE"
  [ ! -f "$SUDOERS_DIR/virtualmin-deploy-example-deploy" ]
  [ ! -f "$SSHD_CONFIG_DIR/90-deploy-example-deploy.conf" ]
  [ ! -f "$EXEC_WRAPPER_PATH" ]
}

@test "setup_deploy_user aborts without writing sudoers when visudo fails" {
  run env FAIL_VISUDO=true bash "$REPO_ROOT/setup_deploy_user.sh" -d example.com -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"visudo -cf"* ]]
  [ ! -f "$SUDOERS_DIR/virtualmin-deploy-example-deploy" ]
}

@test "setup_deploy_user rolls back sshd drop-in when sshd -t fails" {
  run env FAIL_SSHD=true bash "$REPO_ROOT/setup_deploy_user.sh" -d example.com -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"sshd -t"* ]]
  [ ! -f "$SSHD_CONFIG_DIR/90-deploy-example-deploy.conf" ]
}
