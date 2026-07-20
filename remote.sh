#!/usr/bin/env bash
set -Eeuo pipefail

readonly ARTIFACT_ROOT="/opt/artifacts"

fail() {
  printf 'push-artifact remote: %s\n' "$*" >&2
  exit 1
}

validate_component() {
  local label="$1"
  local value="$2"

  [[ "$value" != "." && "$value" != ".." ]] || fail "$label cannot be '.' or '..'"
  [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] ||
    fail "$label contains unsupported characters or is longer than 128 characters"
}

validate_hash() {
  local value="$1"
  [[ "$value" =~ ^[0-9a-f]{40}$ || "$value" =~ ^[0-9a-f]{64}$ ]] ||
    fail "git hash must be a normalized 40- or 64-character hexadecimal commit SHA"
}

validate_identity() {
  validate_component "app name" "$1"
  validate_component "version" "$2"
  validate_hash "$3"
}

validate_staging_directory() {
  local parent="$1"
  local git_hash="$2"
  local staging="$3"
  local prefix="${parent}/.${git_hash}.upload."

  [[ "$staging" == "$prefix"* ]] || fail "refusing to operate on an unexpected staging path"
  [[ "$staging" =~ ^[A-Za-z0-9_./-]+$ ]] || fail "staging path contains unexpected characters"
  [[ -d "$staging" && ! -L "$staging" ]] || fail "staging directory does not exist"
}

prepare() {
  local app_name="$1"
  local version="$2"
  local git_hash="$3"
  validate_identity "$app_name" "$version" "$git_hash"

  local parent="${ARTIFACT_ROOT}/${app_name}/${version}"
  local final="${parent}/${git_hash}"

  umask 022
  install -d -m 0755 -- "$parent"
  if [[ -d "$final" && ! -L "$final" ]]; then
    printf 'existing\n'
    return
  fi
  [[ ! -e "$final" && ! -L "$final" ]] || fail "artifact target exists but is not a directory: $final"

  local staging
  staging="$(mktemp -d "${parent}/.${git_hash}.upload.XXXXXXXXXX")"
  chmod 0755 -- "$staging"
  printf 'staging:%s\n' "$staging"
}

publish() {
  local app_name="$1"
  local version="$2"
  local git_hash="$3"
  local staging="$4"
  validate_identity "$app_name" "$version" "$git_hash"

  local parent="${ARTIFACT_ROOT}/${app_name}/${version}"
  local final="${parent}/${git_hash}"
  validate_staging_directory "$parent" "$git_hash" "$staging"

  exec 9>"${parent}/.publish.lock"
  flock -x 9
  if [[ -d "$final" && ! -L "$final" ]]; then
    rm -rf -- "$staging" || printf 'push-artifact remote: warning: failed to remove redundant staging directory: %s\n' "$staging" >&2
    printf 'existing\n'
    return
  fi
  [[ ! -e "$final" && ! -L "$final" ]] || fail "artifact target exists but is not a directory: $final"
  mv -T -- "$staging" "$final"
  printf 'published\n'
}

cleanup() {
  local app_name="$1"
  local version="$2"
  local git_hash="$3"
  local staging="$4"
  validate_identity "$app_name" "$version" "$git_hash"

  local parent="${ARTIFACT_ROOT}/${app_name}/${version}"
  validate_staging_directory "$parent" "$git_hash" "$staging"
  rm -rf -- "$staging"
}

main() {
  [[ "$#" -ge 1 ]] || fail "missing operation"
  local operation="$1"
  shift

  case "$operation" in
    prepare)
      [[ "$#" -eq 3 ]] || fail "prepare expects app name, version, and git hash"
      prepare "$@"
      ;;
    publish)
      [[ "$#" -eq 4 ]] || fail "publish expects app name, version, git hash, and staging path"
      publish "$@"
      ;;
    cleanup)
      [[ "$#" -eq 4 ]] || fail "cleanup expects app name, version, git hash, and staging path"
      cleanup "$@"
      ;;
    *)
      fail "unknown operation: $operation"
      ;;
  esac
}

main "$@"
