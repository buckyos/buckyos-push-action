#!/usr/bin/env bash
set -Eeuo pipefail

log() {
  printf 'push-artifact: %s\n' "$*"
}

warn() {
  printf 'push-artifact: warning: %s\n' "$*" >&2
}

fail() {
  printf 'push-artifact: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command is not available: $1"
}

validate_component() {
  local label="$1"
  local value="$2"

  [[ "$value" != "." && "$value" != ".." ]] || fail "$label cannot be '.' or '..'"
  [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] ||
    fail "$label contains unsupported characters or is longer than 128 characters"
}

normalize_relative_path() {
  local raw="$1"
  [[ "$raw" != /* ]] || fail "artifact path must be relative to the workspace: $raw"

  local -a components=()
  local -a normalized_components=()
  local component
  IFS='/' read -r -a components <<< "$raw"

  for component in "${components[@]}"; do
    case "$component" in
      ""|".")
        ;;
      "..")
        fail "artifact path cannot contain '..': $raw"
        ;;
      *)
        normalized_components+=("$component")
        ;;
    esac
  done

  if [[ "${#normalized_components[@]}" -eq 0 ]]; then
    printf '.\n'
    return
  fi

  local normalized="${normalized_components[0]}"
  local index
  for ((index = 1; index < ${#normalized_components[@]}; index++)); do
    normalized+="/${normalized_components[index]}"
  done
  printf '%s\n' "$normalized"
}

ensure_no_symlink_ancestor() {
  local workspace="$1"
  local relative_path="$2"
  [[ "$relative_path" != "." ]] || return 0

  local -a components=()
  local current="$workspace"
  local index
  IFS='/' read -r -a components <<< "$relative_path"

  for ((index = 0; index + 1 < ${#components[@]}; index++)); do
    current+="/${components[index]}"
    [[ ! -L "$current" ]] || fail "artifact path traverses a symbolic-link ancestor: $relative_path"
  done
}

contains_value() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    [[ "$item" != "$needle" ]] || return 0
  done
  return 1
}

collect_parent_paths() {
  local relative_path="$1"
  [[ "$relative_path" != "." && "$relative_path" == */* ]] || return 0

  local parent="${relative_path%/*}"
  local -a reversed=()
  while [[ -n "$parent" && "$parent" != "." ]]; do
    reversed+=("$parent")
    [[ "$parent" == */* ]] || break
    parent="${parent%/*}"
  done

  local index
  for ((index = ${#reversed[@]} - 1; index >= 0; index--)); do
    if ! contains_value "${reversed[index]}" "${parent_paths[@]}"; then
      parent_paths+=("${reversed[index]}")
    fi
  done
}

validate_connection_configuration() {
  [[ "$DEPLOYMENT_PORT" == "22" ]] || fail "internal deployment port must be 22"
  [[ "$ARTIFACT_ROOT" == "/opt/artifacts" ]] || fail "internal artifact root must be /opt/artifacts"

  [[ -n "$deployment_host" ]] || fail "host is required"
  [[ "$deployment_host" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,252}$ ]] ||
    fail "host contains unsupported characters or is longer than 253 characters"
  [[ "$deployment_user" =~ ^[A-Za-z_][A-Za-z0-9._-]{0,63}$ ]] ||
    fail "user is required and must be a valid SSH user name"
  [[ -n "$deployment_known_hosts" ]] || fail "known-hosts is required"
}

write_output() {
  local name="$1"
  local value="$2"
  [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
  printf '%s=%s\n' "$name" "$value" >> "$GITHUB_OUTPUT"
}

write_success_outputs() {
  local skipped="$1"
  local artifact_directory="${ARTIFACT_ROOT}/${app_name}/${version}/${git_hash}"
  write_output "artifact-directory" "$artifact_directory"
  write_output "git-hash" "$git_hash"
  write_output "upload-skipped" "$skipped"
}

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=config.sh
source "$SCRIPT_DIR/config.sh"

require_command git
require_command mktemp
require_command ssh
require_command ssh-keygen
require_command tar

runner_is_linux=1
if [[ "$(uname -s)" != "Linux" ]]; then
  runner_is_linux=0
  warn "non-Linux runners do not have guaranteed Unix permission or symbolic-link preservation"
fi

if [[ -n "${PUSH_ARTIFACT_ACTION_REF:-}" && "$PUSH_ARTIFACT_ACTION_REF" != "main" ]]; then
  fail "this Action must be referenced from @main; received ref: $PUSH_ARTIFACT_ACTION_REF"
fi

repository_owner="${PUSH_ARTIFACT_REPOSITORY_OWNER:-}"
[[ "$repository_owner" == "buckyos" ]] ||
  fail "only repositories in the buckyos organization may use this Action"

deployment_host="${PUSH_ARTIFACT_HOST:-}"
deployment_user="${PUSH_ARTIFACT_USER:-}"
deployment_known_hosts="${PUSH_ARTIFACT_KNOWN_HOSTS:-}"
validate_connection_configuration

workspace="${PUSH_ARTIFACT_WORKSPACE:-}"
[[ -n "$workspace" && -d "$workspace" ]] || fail "github.workspace is missing or is not a directory"
workspace="$(cd -- "$workspace" && pwd -P)"

app_name="${PUSH_ARTIFACT_APP_NAME:-}"
if [[ -z "$app_name" ]]; then
  repository="${PUSH_ARTIFACT_REPOSITORY:-}"
  [[ "$repository" == "${repository_owner}/"* && "$repository" != */ ]] ||
    fail "app-name is empty and github.repository cannot provide a repository name"
  app_name="${repository##*/}"
fi
validate_component "app name" "$app_name"

version="${PUSH_ARTIFACT_VERSION:-}"
[[ -n "$version" ]] || fail "version is required"
validate_component "version" "$version"

git_hash="${PUSH_ARTIFACT_GIT_HASH:-}"
if [[ -z "$git_hash" ]]; then
  git_hash="$(git -C "$workspace" rev-parse --verify 'HEAD^{commit}')" ||
    fail "git-hash is empty and the current checkout commit cannot be resolved"
fi
git_hash="$(printf '%s' "$git_hash" | tr '[:upper:]' '[:lower:]')"
[[ "$git_hash" =~ ^[0-9a-f]{40}$ || "$git_hash" =~ ^[0-9a-f]{64}$ ]] ||
  fail "git-hash must be a full 40- or 64-character hexadecimal commit SHA"

artifact_input="${PUSH_ARTIFACT_PATHS:-}"
[[ -n "$artifact_input" ]] || fail "artifact-path is required"

declare -a artifact_paths=()
declare -a parent_paths=()
while IFS= read -r raw_path || [[ -n "$raw_path" ]]; do
  raw_path="${raw_path%$'\r'}"
  [[ -n "$raw_path" ]] || continue

  normalized_path="$(normalize_relative_path "$raw_path")"
  if contains_value "$normalized_path" "${artifact_paths[@]}"; then
    fail "artifact-path contains a duplicate entry: $normalized_path"
  fi

  candidate="${workspace}/${normalized_path}"
  [[ -e "$candidate" || -L "$candidate" ]] || fail "artifact path does not exist: $normalized_path"
  ensure_no_symlink_ancestor "$workspace" "$normalized_path"
  artifact_paths+=("$normalized_path")
  collect_parent_paths "$normalized_path"
done <<< "$artifact_input"

[[ "${#artifact_paths[@]}" -gt 0 ]] || fail "artifact-path does not contain any path"

flatten_single_directory=0
if [[ "${#artifact_paths[@]}" -eq 1 ]]; then
  single_candidate="${workspace}/${artifact_paths[0]}"
  if [[ -d "$single_candidate" && ! -L "$single_candidate" ]]; then
    flatten_single_directory=1
  fi
fi

private_key="${PUSH_ARTIFACT_SSH_PRIVATE_KEY:-}"
[[ -n "$private_key" ]] || fail "ssh-private-key is required"

ssh_directory="$(mktemp -d "${RUNNER_TEMP:-/tmp}/push-artifact.XXXXXXXXXX")"
chmod 0700 -- "$ssh_directory"
key_file="${ssh_directory}/identity"
known_hosts_file="${ssh_directory}/known_hosts"
printf '%s\n' "$private_key" | tr -d '\r' > "$key_file"
printf '%s\n' "$deployment_known_hosts" | tr -d '\r' > "$known_hosts_file"
chmod 0600 -- "$key_file" "$known_hosts_file"
unset private_key deployment_known_hosts PUSH_ARTIFACT_SSH_PRIVATE_KEY PUSH_ARTIFACT_KNOWN_HOSTS

ssh-keygen -l -f "$known_hosts_file" >/dev/null 2>&1 ||
  fail "known-hosts does not contain a valid OpenSSH host key"
ssh-keygen -F "$deployment_host" -f "$known_hosts_file" >/dev/null 2>&1 ||
  fail "known-hosts does not contain an entry for host: $deployment_host"

declare -a ssh_options=(
  -p "$DEPLOYMENT_PORT"
  -i "$key_file"
  -o BatchMode=yes
  -o ConnectTimeout=20
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=yes
  -o "UserKnownHostsFile=$known_hosts_file"
  -o GlobalKnownHostsFile=/dev/null
  -o LogLevel=ERROR
)
readonly ssh_target="${deployment_user}@${deployment_host}"

staging_directory=""
published=0
cleanup_local_and_remote() {
  local status="$?"
  trap - EXIT

  if [[ "$published" -eq 0 && -n "$staging_directory" ]]; then
    ssh "${ssh_options[@]}" "$ssh_target" bash -s -- cleanup \
      "$app_name" "$version" "$git_hash" "$staging_directory" \
      < "$SCRIPT_DIR/remote.sh" >/dev/null 2>&1 || true
  fi
  rm -rf -- "$ssh_directory"
  exit "$status"
}
trap cleanup_local_and_remote EXIT

log "preparing immutable artifact directory for ${app_name}/${version}/${git_hash}"
prepare_result="$(
  ssh "${ssh_options[@]}" "$ssh_target" bash -s -- prepare \
    "$app_name" "$version" "$git_hash" < "$SCRIPT_DIR/remote.sh"
)"

artifact_directory="${ARTIFACT_ROOT}/${app_name}/${version}/${git_hash}"
if [[ "$prepare_result" == "existing" ]]; then
  published=1
  write_success_outputs "true"
  log "artifact directory already exists; skipping upload: $artifact_directory"
  exit 0
fi
[[ "$prepare_result" == staging:* ]] || fail "the remote host returned an unexpected prepare result"
staging_directory="${prepare_result#staging:}"

expected_staging_prefix="${ARTIFACT_ROOT}/${app_name}/${version}/.${git_hash}.upload."
[[ "$staging_directory" == "$expected_staging_prefix"* ]] ||
  fail "the remote host returned an unexpected staging path"
[[ "$staging_directory" =~ ^[A-Za-z0-9_./-]+$ ]] || fail "the remote staging path is invalid"

declare -a tar_arguments=()
if [[ "$flatten_single_directory" -eq 1 ]]; then
  single_directory="${workspace}/${artifact_paths[0]}"
  if [[ "$runner_is_linux" -eq 1 ]]; then
    tar_arguments=(--create --file=- --directory="$single_directory" .)
  else
    tar_arguments=(-cf - -C "$single_directory" .)
  fi
else
  if [[ "$runner_is_linux" -eq 1 ]]; then
    tar_arguments=(--create --file=- --directory="$workspace" --no-recursion)
    for parent_path in "${parent_paths[@]}"; do
      tar_arguments+=("./${parent_path}")
    done
    tar_arguments+=(--recursion)
  else
    tar_arguments=(-cf - -C "$workspace")
  fi
  for artifact_path in "${artifact_paths[@]}"; do
    if [[ "$artifact_path" == "." ]]; then
      tar_arguments+=(".")
    else
      tar_arguments+=("./${artifact_path}")
    fi
  done
fi

log "uploading ${#artifact_paths[@]} artifact path(s)"
tar "${tar_arguments[@]}" |
  ssh "${ssh_options[@]}" "$ssh_target" \
    tar --extract --file=- --preserve-permissions --no-same-owner --directory="$staging_directory"

publish_result="$(
  ssh "${ssh_options[@]}" "$ssh_target" bash -s -- publish \
    "$app_name" "$version" "$git_hash" "$staging_directory" \
    < "$SCRIPT_DIR/remote.sh"
)"
[[ "$publish_result" == "published" || "$publish_result" == "existing" ]] ||
  fail "the remote host returned an unexpected publish result"
published=1

if [[ "$publish_result" == "existing" ]]; then
  write_success_outputs "true"
  log "artifact directory was published by another invocation; skipping upload result: $artifact_directory"
else
  write_success_outputs "false"
  log "published $artifact_directory"
fi
