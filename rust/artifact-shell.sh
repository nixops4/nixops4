#!/usr/bin/env false
# This script is intended to be sourced, not executed directly.
# shellcheck shell=bash

# This script is used to set up the environment that includes
# - the debug builds of the Cargo workspace, which is rooted at the repo root
# - bash completion

rust_artifact_shell_setup() {
  local root="$PWD"
  if ! [[ -f "$root/flake.nix" ]] && [[ -f "$root/../flake.nix" ]]; then
    root="$root/.."
  fi
  if ! [[ -f "$root/flake.nix" ]]; then
    echo >&2 "This script must be sourced from the nixops4 directory, or from its rust directory"
    return 1
  fi
  echo >&2 "Extending PATH to include rust debug builds"
  export PATH="$PATH:$root/target/debug"

  echo >&2 "Extending XDG_DATA_DIRS to include our autocompletions"
  export XDG_DATA_DIRS="$root/target/_nixops4_xdg_data:$XDG_DATA_DIRS"

  if [[ -x "$root/target/debug/nixops4" ]]; then
    echo >&2 "Refreshing bash completion scripts"
    mkdir -p "$root/target/_nixops4_xdg_data/bash-completion/completions"
    COMPLETE=bash "$root/target/debug/nixops4" \
      > "$root/target/_nixops4_xdg_data/bash-completion/completions/nixops4"
  else
    echo >&2 -e "\033[1;35mwarning:\033[0m nixops4 not built yet, skipping completion generation"
    echo >&2 "To refresh shell completions, run"
    echo >&2 "  cargo build"
    echo >&2 "  source rust/artifact-shell.sh"
  fi
}
rust_artifact_shell_setup
