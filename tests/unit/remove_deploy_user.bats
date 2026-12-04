#!/usr/bin/env bats

bats_require_minimum_version 1.5.0
load test_helper

setup() {
  setup_test_env

  export SUDOERS_DIR="$TEST_TMP/sudoers.d"
  export SSHD_CONFIG_DIR="$TEST_TMP/sshd_config.d"
  export EXEC_WRAPPER_PATH="$TEST_TMP/sbin/virtualmin-deploy-exec"
  export EXISTING_USERS_FILE="$TEST_TMP/existing_users.state"

  mkdir -p "$SUDOERS_DIR" "$SSHD_CONFIG_DIR" "$(dirname "$EXEC_WRAPPER_PATH")"

  cat >"$EXISTING_USERS_FILE" <<'EOF'
example.org
example.org-deploy
example-deploy
EOF

  cat >"$SSHD_CONFIG_DIR/90-deploy-example_org-deploy.conf" <<'EOF'
Match User example.org-deploy
    ForceCommand /usr/local/sbin/virtualmin-deploy-exec example.org
EOF
  cat >"$SUDOERS_DIR/virtualmin-deploy-example_org-deploy" <<'EOF'
example.org-deploy ALL=(example.org) NOPASSWD: ALL
EOF

  cat >"$SSHD_CONFIG_DIR/90-deploy-example-deploy.conf" <<'EOF'
Match User example-deploy
    ForceCommand /usr/local/sbin/virtualmin-deploy-exec example
EOF
  cat >"$SUDOERS_DIR/virtualmin-deploy-example-deploy" <<'EOF'
example-deploy ALL=(example) NOPASSWD: ALL
EOF

  printf '#!/usr/bin/env bash\nexit 0\n' >"$EXEC_WRAPPER_PATH"
  chmod 755 "$EXEC_WRAPPER_PATH"

  create_mock id '
if [[ "${1:-}" == "-u" ]]; then
  echo "0"
  exit 0
elif [[ "${1:-}" == "-un" ]]; then
  echo "root"
  exit 0
elif [[ -n "${1:-}" ]]; then
  grep -qxF "$1" "$EXISTING_USERS_FILE" 2>/dev/null && exit 0
  exit 1
fi
exit 1
'

  create_mock userdel '
echo "userdel $*" >>"$MOCK_LOG"
user="${!#}"
grep -vxF "$user" "$EXISTING_USERS_FILE" >"$EXISTING_USERS_FILE.tmp" || true
mv "$EXISTING_USERS_FILE.tmp" "$EXISTING_USERS_FILE"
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

@test "remove_deploy_user rejects root" {
  run bash "$REPO_ROOT/remove_deploy_user.sh" -u root -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"root"* ]]
}

@test "remove_deploy_user refuses unmanaged user without --force" {
  run bash "$REPO_ROOT/remove_deploy_user.sh" -u example.org -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not appear to be managed"* ]]
  grep -qxF "example.org" "$EXISTING_USERS_FILE"
}

@test "remove_deploy_user removes user, sudoers, and sshd drop-in, keeping shared wrapper while other deploy users remain" {
  run bash "$REPO_ROOT/remove_deploy_user.sh" -u example.org-deploy -y
  [ "$status" -eq 0 ]

  [ ! -f "$SSHD_CONFIG_DIR/90-deploy-example_org-deploy.conf" ]
  [ ! -f "$SUDOERS_DIR/virtualmin-deploy-example_org-deploy" ]
  grep -qF "userdel -r example.org-deploy" "$MOCK_LOG"
  grep -qF "systemctl reload ssh.service" "$MOCK_LOG"
  # Wrapper remains because example-deploy is still configured
  [ -f "$EXEC_WRAPPER_PATH" ]
}

@test "remove_deploy_user removes shared wrapper when last deploy user is deleted" {
  run bash "$REPO_ROOT/remove_deploy_user.sh" -u example.org-deploy -y
  [ "$status" -eq 0 ]
  [ -f "$EXEC_WRAPPER_PATH" ]

  run bash "$REPO_ROOT/remove_deploy_user.sh" -u example-deploy -y
  [ "$status" -eq 0 ]
  [ ! -f "$EXEC_WRAPPER_PATH" ]
}

@test "remove_deploy_user supports --keep-home" {
  run bash "$REPO_ROOT/remove_deploy_user.sh" -u example-deploy --keep-home -y
  [ "$status" -eq 0 ]
  grep -qF "userdel example-deploy" "$MOCK_LOG"
  run ! grep -qF "userdel -r example-deploy" "$MOCK_LOG"
}

@test "remove_deploy_user --dry-run makes no changes" {
  run bash "$REPO_ROOT/remove_deploy_user.sh" -u example.org-deploy --dry-run -y
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] Would remove OpenSSH drop-in"* ]]
  [[ "$output" == *"[dry-run] Would delete Unix user 'example.org-deploy'"* ]]
  [ -f "$SSHD_CONFIG_DIR/90-deploy-example_org-deploy.conf" ]
  [ -f "$SUDOERS_DIR/virtualmin-deploy-example_org-deploy" ]
  grep -qxF "example.org-deploy" "$EXISTING_USERS_FILE"
}

@test "remove_deploy_user restores sshd drop-in if sshd -t fails" {
  run env FAIL_SSHD=true bash "$REPO_ROOT/remove_deploy_user.sh" -u example.org-deploy -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Restored file"* ]]
  [ -f "$SSHD_CONFIG_DIR/90-deploy-example_org-deploy.conf" ]
  [ -f "$SUDOERS_DIR/virtualmin-deploy-example_org-deploy" ]
  grep -qxF "example.org-deploy" "$EXISTING_USERS_FILE"
}
