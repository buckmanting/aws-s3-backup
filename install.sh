#!/usr/bin/env bash

set -euo pipefail

PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log() {
  printf '%s [INFO] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"
}

die() {
  printf '%s [ERROR] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >&2
  exit 1
}

ensure_formula() {
  local brew_bin="$1"
  local formula="$2"

  if "$brew_bin" list --formula "$formula" >/dev/null 2>&1; then
    log "Homebrew formula '$formula' is already installed."
    return 0
  fi

  log "Installing Homebrew formula '$formula'."
  "$brew_bin" install "$formula"
}

main() {
  local brew_bin=""
  local brew_prefix=""
  local python_bin=""

  brew_bin="$(command -v brew 2>/dev/null || true)"
  [ -n "$brew_bin" ] || die "Homebrew was not found. Install Homebrew before running this script."

  brew_prefix="$("$brew_bin" --prefix)"
  PATH="$brew_prefix/bin:$brew_prefix/sbin:$PATH"
  export PATH
  export PIP_DISABLE_PIP_VERSION_CHECK=1

  ensure_formula "$brew_bin" awscli
  ensure_formula "$brew_bin" python

  python_bin="$(command -v python3 2>/dev/null || true)"
  [ -n "$python_bin" ] || die "python3 was not found after installing Homebrew Python."

  log "Using python interpreter: $python_bin"

  if "$python_bin" -c 'import yaml' >/dev/null 2>&1; then
    log "PyYAML is already available."
  else
    log "Installing PyYAML for the current user."
    "$python_bin" -m pip install --user PyYAML
  fi

  "$python_bin" -c 'import yaml' >/dev/null 2>&1 || die "PyYAML import still fails after installation."

  log "Installation complete."
  log "Verify AWS credentials separately with: aws --profile <profile> sts get-caller-identity"
}

main "$@"
