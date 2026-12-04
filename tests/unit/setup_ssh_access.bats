#!/usr/bin/env bats

bats_require_minimum_version 1.5.0
load test_helper

setup() {
  setup_test_env
  mock_uid 1000 testuser
  chmod 755 "$TEST_HOME"
}

teardown() {
  teardown_test_env
}

get_perms() {
  local path="$1"
  stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path"
}

@test "setup_ssh_access creates .ssh (700) and authorized_keys (600) for current user" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" -y
  [ "$status" -eq 0 ]
  [ -d "$TEST_HOME/.ssh" ]
  [ -f "$TEST_HOME/.ssh/authorized_keys" ]
  [ "$(get_perms "$TEST_HOME/.ssh")" = "700" ]
  [ "$(get_perms "$TEST_HOME/.ssh/authorized_keys")" = "600" ]
  [[ "$output" == *"Created SSH directory"* ]]
  [[ "$output" == *"Created $TEST_HOME/.ssh/authorized_keys"* ]]
}

@test "setup_ssh_access displays existing authorized_keys lines and fingerprints" {
  mkdir -p "$TEST_HOME/.ssh"
  local existing_key="$TEST_TMP/existing_ed25519"
  ssh-keygen -q -t ed25519 -N "" -C "alice@workstation" -f "$existing_key"
  cp "${existing_key}.pub" "$TEST_HOME/.ssh/authorized_keys"
  chmod 755 "$TEST_HOME/.ssh"
  chmod 644 "$TEST_HOME/.ssh/authorized_keys"

  run bash "$REPO_ROOT/setup_ssh_access.sh" -y
  [ "$status" -eq 0 ]
  [ "$(get_perms "$TEST_HOME/.ssh")" = "700" ]
  [ "$(get_perms "$TEST_HOME/.ssh/authorized_keys")" = "600" ]
  [[ "$output" == *"Existing contents of $TEST_HOME/.ssh/authorized_keys:"* ]]
  [[ "$output" == *"1: ssh-ed25519 "* ]]
  [[ "$output" == *"Fingerprints:"* ]]
  [[ "$output" == *"alice@workstation"* ]]
}

@test "setup_ssh_access warns when home directory is group or world writable" {
  chmod 775 "$TEST_HOME"

  run bash "$REPO_ROOT/setup_ssh_access.sh" -y
  [ "$status" -eq 0 ]
  [[ "$output" == *"StrictModes"* ]]
  [[ "$output" == *"chmod go-w"* ]]
}

@test "setup_ssh_access adds validated incoming keys and deduplicates by fingerprint" {
  local key1="$TEST_TMP/key1"
  local key2="$TEST_TMP/key2"
  ssh-keygen -q -t ed25519 -N "" -C "key1@host" -f "$key1"
  ssh-keygen -q -t ed25519 -N "" -C "key2@host" -f "$key2"
  local pub1
  pub1="$(cat "${key1}.pub")"

  run bash "$REPO_ROOT/setup_ssh_access.sh" \
    -k "$pub1" \
    --ssh-key-file "${key2}.pub" \
    -k "$pub1" \
    -y

  [ "$status" -eq 0 ]
  [[ "$output" == *"Key already present in authorized_keys (skipped)"* ]]
  [ "$(wc -l <"$TEST_HOME/.ssh/authorized_keys" | tr -d ' ')" = "2" ]
}

@test "setup_ssh_access rejects invalid incoming SSH public key" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" -k "not-a-valid-key" -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid SSH public key"* ]]
}

@test "setup_ssh_access rejects targeting another user when not root" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" -u deploy -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires root privileges"* ]]
}

@test "setup_ssh_access targets another user as root and fixes ownership" {
  mock_uid 0 root
  mkdir -p "$TEST_TMP/home_deploy"
  chmod 755 "$TEST_TMP/home_deploy"

  create_mock getent '
if [[ "$1" == "passwd" && "$2" == "deploy" ]]; then
  echo "deploy:x:1001:1001::'"$TEST_TMP"'/home_deploy:/bin/bash"
  exit 0
fi
exit 2
'
  create_mock chown 'echo "chown $*" >>"$MOCK_LOG"'

  run bash "$REPO_ROOT/setup_ssh_access.sh" -u deploy -y
  [ "$status" -eq 0 ]
  [ -d "$TEST_TMP/home_deploy/.ssh" ]
  [ -f "$TEST_TMP/home_deploy/.ssh/authorized_keys" ]
  grep -qF "chown deploy:deploy $TEST_TMP/home_deploy/.ssh" "$MOCK_LOG"
  grep -qF "chown deploy:deploy $TEST_TMP/home_deploy/.ssh/authorized_keys" "$MOCK_LOG"
}

@test "setup_ssh_access scans and adds hashed known_hosts with 600 permissions and deduplicates" {
  local host_key="$TEST_TMP/host_ed25519"
  ssh-keygen -q -t ed25519 -N "" -f "$host_key"
  local pub_parts
  pub_parts="$(awk '{print $1 " " $2}' "${host_key}.pub")"

  create_mock ssh-keyscan '
echo "ssh-keyscan $*" >>"$MOCK_LOG"
echo "|1|c2FsdDE=|aGFzaDE= '"$pub_parts"'"
'

  run bash "$REPO_ROOT/setup_ssh_access.sh" --known-host "github.com:2222" -y
  [ "$status" -eq 0 ]
  [ -f "$TEST_HOME/.ssh/known_hosts" ]
  [ "$(get_perms "$TEST_HOME/.ssh/known_hosts")" = "600" ]
  grep -qF "ssh-keyscan -H -T 5 -p 2222 github.com" "$MOCK_LOG"
  [[ "$output" == *"Added 1 host key(s) for 'github.com:2222'"* ]]

  # Running again with a different random salt should still deduplicate
  create_mock ssh-keyscan '
echo "|1|c2FsdDI=|aGFzaDI= '"$pub_parts"'"
'
  run bash "$REPO_ROOT/setup_ssh_access.sh" --known-host "github.com:2222" -y
  [ "$status" -eq 0 ]
  [[ "$output" == *"Added 0 host key(s) for 'github.com:2222'"*"(1 already present)"* ]]
  [ "$(wc -l <"$TEST_HOME/.ssh/known_hosts" | tr -d ' ')" = "1" ]
}

@test "setup_ssh_access rejects invalid known_hosts specification" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" --known-host "bad;host" -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid host specification"* ]]
}

@test "setup_ssh_access generates ed25519 keypair with secure permissions and refuses overwrite" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" \
    --generate-key \
    --key-name id_deploy \
    --key-comment "deploy@srv" \
    --empty-passphrase \
    -y

  [ "$status" -eq 0 ]
  [ -f "$TEST_HOME/.ssh/id_deploy" ]
  [ -f "$TEST_HOME/.ssh/id_deploy.pub" ]
  [ "$(get_perms "$TEST_HOME/.ssh/id_deploy")" = "600" ]
  [ "$(get_perms "$TEST_HOME/.ssh/id_deploy.pub")" = "644" ]
  [[ "$output" == *"Generated new ed25519 SSH keypair"* ]]
  [[ "$output" == *"ssh-ed25519 "* ]]
  [[ "$output" == *"deploy@srv"* ]]

  # Re-running with same key name in non-interactive mode must refuse to overwrite
  run bash "$REPO_ROOT/setup_ssh_access.sh" \
    --generate-key \
    --key-name id_deploy \
    --empty-passphrase \
    -y

  [ "$status" -eq 1 ]
  [[ "$output" == *"already exists"* ]]
}

@test "setup_ssh_access rejects non-interactive key generation without --empty-passphrase" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" --generate-key -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"--empty-passphrase"* ]]
}

@test "setup_ssh_access rejects path traversal in --key-name" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" --generate-key --key-name "../evil" --empty-passphrase -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid key filename"* ]]
}

@test "setup_ssh_access rejects conflicting --generate-key and --no-generate-key flags" {
  run bash "$REPO_ROOT/setup_ssh_access.sh" --generate-key --no-generate-key -y
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot specify both"* ]]
}
