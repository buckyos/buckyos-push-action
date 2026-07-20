#!/usr/bin/env bash
set -Eeuo pipefail

fail() {
  printf 'test: %s\n' "$*" >&2
  exit 1
}

assert_exists() {
  [[ -e "$1" || -L "$1" ]] || fail "expected path to exist: $1"
}

assert_not_exists() {
  [[ ! -e "$1" && ! -L "$1" ]] || fail "expected path not to exist: $1"
}

assert_equals() {
  [[ "$1" == "$2" ]] || fail "expected '$2', got '$1'"
}

readonly PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/push-artifact-tests.XXXXXXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

action_dir="$TEST_ROOT/action"
workspace="$TEST_ROOT/workspace"
remote_root="$TEST_ROOT/remote-artifacts"
fake_bin="$TEST_ROOT/bin"
mkdir -p "$action_dir" "$workspace/a/b" "$remote_root" "$fake_bin"
cp -R "$PROJECT_DIR"/. "$action_dir"/

sed -i "s#/opt/artifacts#$remote_root#g" "$action_dir/config.sh"
sed -i "s#/opt/artifacts#$remote_root#g" \
  "$action_dir/push-artifact.sh" "$action_dir/remote.sh"

cat > "$fake_bin/ssh" <<'FAKE_SSH'
#!/usr/bin/env bash
set -Eeuo pipefail

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    -i|-o|-p)
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -*)
      shift
      ;;
    *)
      break
      ;;
  esac
done

[[ "$#" -gt 0 ]] || exit 2
[[ "$1" == "deployer@test-host" ]] || exit 3
shift # user@host target

if [[ "${1:-}" == "bash" && "${2:-}" == "-s" && "${3:-}" == "--" ]]; then
  shift 3
  remote_script="$(mktemp)"
  trap 'rm -f -- "$remote_script"' EXIT
  cat > "$remote_script"
  bash "$remote_script" "$@"
  exit
fi

if [[ "${1:-}" == "tar" && "${FAKE_SSH_FAIL_EXTRACT:-0}" == "1" ]]; then
  exit 42
fi

exec "$@"
FAKE_SSH
chmod +x "$fake_bin/ssh"

ssh-keygen -q -t ed25519 -N '' -f "$TEST_ROOT/host-key"
read -r host_key_type host_key_value _ < "$TEST_ROOT/host-key.pub"
export PUSH_ARTIFACT_HOST="test-host"
export PUSH_ARTIFACT_USER="deployer"
export PUSH_ARTIFACT_KNOWN_HOSTS="test-host ${host_key_type} ${host_key_value}"
export PUSH_ARTIFACT_REPOSITORY_OWNER="buckyos"

printf '#!/usr/bin/env bash\nprintf "ok\\n"\n' > "$workspace/a/b/server"
printf 'configuration\n' > "$workspace/a/c.txt"
printf 'must not upload\n' > "$workspace/a/not-selected.txt"
printf 'space\n' > "$workspace/file with space.txt"
mkdir -p "$workspace/single/c"
printf 'nested\n' > "$workspace/single/c/value.txt"
printf 'flat\n' > "$workspace/single/d.txt"
printf 'hidden\n' > "$workspace/single/.hidden"
ln -s 'd.txt' "$workspace/single/link"
ln -s 'a/c.txt' "$workspace/d"
chmod 0711 "$workspace/a"
chmod 0750 "$workspace/a/b"
chmod 0751 "$workspace/a/b/server"
chmod 0640 "$workspace/a/c.txt"
chmod 0750 "$workspace/single"
chmod 0700 "$workspace/single/c"
chmod 0644 "$workspace/single/d.txt"

git -C "$workspace" init -q
git -C "$workspace" config user.name test
git -C "$workspace" config user.email test@example.invalid
git -C "$workspace" add .
git -C "$workspace" commit -qm initial
git_hash="$(git -C "$workspace" rev-parse HEAD)"

outside_owner_log="$TEST_ROOT/outside-owner.log"
if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_REPOSITORY_OWNER=outside \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  "$action_dir/push-artifact.sh" >"$outside_owner_log" 2>&1; then
  fail "a repository outside the buckyos organization unexpectedly succeeded"
fi
rg -q 'only repositories in the buckyos organization may use this Action' "$outside_owner_log"

missing_host_log="$TEST_ROOT/missing-host.log"
if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_HOST='' \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  "$action_dir/push-artifact.sh" >"$missing_host_log" 2>&1; then
  fail "an empty host input unexpectedly succeeded"
fi
rg -q 'host is required' "$missing_host_log"

mismatched_known_hosts_log="$TEST_ROOT/mismatched-known-hosts.log"
if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_KNOWN_HOSTS="other-host ${host_key_type} ${host_key_value}" \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_VERSION=3 \
  PUSH_ARTIFACT_GIT_HASH="$git_hash" \
  PUSH_ARTIFACT_PATHS='a/c.txt' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
  "$action_dir/push-artifact.sh" >"$mismatched_known_hosts_log" 2>&1; then
  fail "known-hosts without the target host unexpectedly succeeded"
fi
rg -q 'known-hosts does not contain an entry for host: test-host' "$mismatched_known_hosts_log"

output_file="$TEST_ROOT/output"
PATH="$fake_bin:$PATH" \
RUNNER_TEMP="$TEST_ROOT" \
GITHUB_OUTPUT="$output_file" \
PUSH_ARTIFACT_ACTION_REF=main \
PUSH_ARTIFACT_WORKSPACE="$workspace" \
PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
PUSH_ARTIFACT_APP_NAME='' \
PUSH_ARTIFACT_VERSION=1.2.3 \
PUSH_ARTIFACT_GIT_HASH='' \
PUSH_ARTIFACT_PATHS=$'a/b\na/c.txt\nd' \
PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
  "$action_dir/push-artifact.sh"

final="$remote_root/example-app/1.2.3/$git_hash"
assert_exists "$final/a/b/server"
assert_exists "$final/a/c.txt"
assert_exists "$final/d"
assert_not_exists "$final/a/not-selected.txt"
assert_equals "$(readlink "$final/d")" 'a/c.txt'
assert_equals "$(stat -c %a "$final/a")" '711'
assert_equals "$(stat -c %a "$final/a/b")" '750'
assert_equals "$(stat -c %a "$final/a/b/server")" '751'
assert_equals "$(stat -c %a "$final/a/c.txt")" '640'
rg -q "^artifact-directory=${final}$" "$output_file"
rg -q "^git-hash=${git_hash}$" "$output_file"
rg -q '^upload-skipped=false$' "$output_file"

printf 'changed after publish\n' > "$workspace/a/c.txt"
existing_output="$TEST_ROOT/existing-output"
existing_log="$TEST_ROOT/existing.log"
if ! PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  GITHUB_OUTPUT="$existing_output" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_VERSION=1.2.3 \
  PUSH_ARTIFACT_PATHS='a/c.txt' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
    "$action_dir/push-artifact.sh" >"$existing_log" 2>&1; then
  fail "publishing an existing immutable directory unexpectedly failed"
fi
rg -q 'artifact directory already exists; skipping upload:' "$existing_log"
rg -q '^upload-skipped=true$' "$existing_output"
assert_equals "$(tr -d '\n' < "$final/a/c.txt")" 'configuration'

explicit_hash='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
PATH="$fake_bin:$PATH" \
RUNNER_TEMP="$TEST_ROOT" \
PUSH_ARTIFACT_ACTION_REF=main \
PUSH_ARTIFACT_WORKSPACE="$workspace" \
PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
PUSH_ARTIFACT_APP_NAME=custom-app \
PUSH_ARTIFACT_VERSION=2 \
PUSH_ARTIFACT_GIT_HASH="$explicit_hash" \
PUSH_ARTIFACT_PATHS='file with space.txt' \
PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
  "$action_dir/push-artifact.sh" >/dev/null
assert_exists "$remote_root/custom-app/2/$explicit_hash/file with space.txt"

flatten_hash='cccccccccccccccccccccccccccccccccccccccc'
PATH="$fake_bin:$PATH" \
RUNNER_TEMP="$TEST_ROOT" \
PUSH_ARTIFACT_ACTION_REF=main \
PUSH_ARTIFACT_WORKSPACE="$workspace" \
PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
PUSH_ARTIFACT_APP_NAME=flatten-app \
PUSH_ARTIFACT_VERSION=2 \
PUSH_ARTIFACT_GIT_HASH="$flatten_hash" \
PUSH_ARTIFACT_PATHS='single' \
PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
  "$action_dir/push-artifact.sh" >/dev/null
flattened="$remote_root/flatten-app/2/$flatten_hash"
assert_exists "$flattened/c/value.txt"
assert_exists "$flattened/d.txt"
assert_exists "$flattened/.hidden"
assert_exists "$flattened/link"
assert_not_exists "$flattened/single"
assert_equals "$(readlink "$flattened/link")" 'd.txt'
assert_equals "$(stat -c %a "$flattened")" '750'
assert_equals "$(stat -c %a "$flattened/c")" '700'
assert_equals "$(stat -c %a "$flattened/d.txt")" '644'

if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=v1 \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_VERSION=3 \
  PUSH_ARTIFACT_PATHS='a/c.txt' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
    "$action_dir/push-artifact.sh" >/dev/null 2>&1; then
  fail "a non-main Action ref unexpectedly succeeded"
fi

if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_VERSION=3 \
  PUSH_ARTIFACT_PATHS='../outside' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
    "$action_dir/push-artifact.sh" >/dev/null 2>&1; then
  fail "a workspace traversal path unexpectedly succeeded"
fi

if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_VERSION=3 \
  PUSH_ARTIFACT_PATHS=$'a/c.txt\n./a/c.txt' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
    "$action_dir/push-artifact.sh" >/dev/null 2>&1; then
  fail "duplicate normalized artifact paths unexpectedly succeeded"
fi

ln -s "$TEST_ROOT" "$workspace/link-parent"
if PATH="$fake_bin:$PATH" \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_VERSION=3 \
  PUSH_ARTIFACT_PATHS='link-parent/workspace/a/c.txt' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
    "$action_dir/push-artifact.sh" >/dev/null 2>&1; then
  fail "a path traversing a symbolic-link ancestor unexpectedly succeeded"
fi

failed_hash='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
if PATH="$fake_bin:$PATH" \
  FAKE_SSH_FAIL_EXTRACT=1 \
  RUNNER_TEMP="$TEST_ROOT" \
  PUSH_ARTIFACT_ACTION_REF=main \
  PUSH_ARTIFACT_WORKSPACE="$workspace" \
  PUSH_ARTIFACT_REPOSITORY=buckyos/example-app \
  PUSH_ARTIFACT_APP_NAME=failure-app \
  PUSH_ARTIFACT_VERSION=4 \
  PUSH_ARTIFACT_GIT_HASH="$failed_hash" \
  PUSH_ARTIFACT_PATHS='a/c.txt' \
  PUSH_ARTIFACT_SSH_PRIVATE_KEY=fake-private-key \
    "$action_dir/push-artifact.sh" >/dev/null 2>&1; then
  fail "a forced remote extraction failure unexpectedly succeeded"
fi
assert_not_exists "$remote_root/failure-app/4/$failed_hash"
if compgen -G "$remote_root/failure-app/4/.${failed_hash}.upload.*" >/dev/null; then
  fail "a failed upload left its remote staging directory behind"
fi

race_hash='dddddddddddddddddddddddddddddddddddddddd'
race_staging_result="$(bash "$action_dir/remote.sh" prepare race-app 5 "$race_hash")"
[[ "$race_staging_result" == staging:* ]] || fail "race prepare did not create a staging directory"
race_staging="${race_staging_result#staging:}"
mkdir -p "$remote_root/race-app/5/$race_hash"
race_publish_result="$(bash "$action_dir/remote.sh" publish race-app 5 "$race_hash" "$race_staging")"
assert_equals "$race_publish_result" 'existing'
assert_not_exists "$race_staging"

printf 'push-artifact tests: ok\n'
