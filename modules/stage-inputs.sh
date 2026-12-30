#!/usr/bin/env bash
# Generic runtime input stager for headless sandboxes: reads a JSON spec file
# (SANDBOX_STAGE_SPEC) and copies read-only staged inputs from SANDBOX_INPUTS_DIR
# (default /run/sandy/inputs) into writable 0700/0600 destinations under $HOME
# (or absolute paths), refusing symlinks and special files fail-closed, preserving
# already-refreshed files on rerun, and exporting envOnPresent variables when sourced.
#
# Safe to both source (`source sandbox-stage-inputs`) and execute (`sandbox-stage-inputs`).
# Never sets `set -e` or calls `exit` when sourced, and never prints secret contents.

_sandbox_stage_assert_safe() {
  local target="$1"
  if [ -L "$target" ]; then
    echo "sandbox-stage-inputs: refusing symlink input: $target" >&2
    return 1
  fi
  if [ -d "$target" ]; then
    local bad
    bad="$(find "$target" \( -type l -o \( ! -type f ! -type d \) \) -print)"
    if [ -n "$bad" ]; then
      echo "sandbox-stage-inputs: refusing symlink or special file inside $target" >&2
      return 1
    fi
  elif [ ! -f "$target" ]; then
    echo "sandbox-stage-inputs: refusing non-regular input: $target" >&2
    return 1
  fi
}

_sandbox_stage_main() {
  local inputs_dir="${SANDBOX_INPUTS_DIR:-/run/sandy/inputs}"
  local spec_file="${SANDBOX_STAGE_SPEC:-}"
  local force="${SANDBOX_STAGE_FORCE:-0}"

  [ -n "$spec_file" ] && [ -r "$spec_file" ] || return 0
  [ -d "$inputs_dir" ] || return 0

  local count idx
  count="$(jq -r 'length' "$spec_file")" || return 1
  idx=0
  while [ "$idx" -lt "$count" ]; do
    local from to mode dir_mode single_name strip_subdir
    from="$(jq -r ".[$idx].from" "$spec_file")"
    to="$(jq -r ".[$idx].to // \"\"" "$spec_file")"
    mode="$(jq -r ".[$idx].mode // \"0600\"" "$spec_file")"
    dir_mode="$(jq -r ".[$idx].dirMode // \"0700\"" "$spec_file")"
    single_name="$(jq -r ".[$idx].singleFileName // \"\"" "$spec_file")"
    strip_subdir="$(jq -r ".[$idx].stripSubdir // \"\"" "$spec_file")"

    # Refuse path traversal or absolute `from` / nested `singleFileName` / `stripSubdir`.
    if [ -z "$from" ] || [[ "$from" == /* ]] || [[ "/$from/" == *"/../"* ]]; then
      echo "sandbox-stage-inputs: refusing unsafe from path: $from" >&2
      return 1
    fi
    if [ -n "$to" ] && [[ "/$to/" == *"/../"* ]]; then
      echo "sandbox-stage-inputs: refusing path traversal in to: $to" >&2
      return 1
    fi
    if [ -n "$single_name" ] && { [[ "$single_name" == */* ]] || [ "$single_name" = ".." ] || [ "$single_name" = "." ]; }; then
      echo "sandbox-stage-inputs: refusing unsafe singleFileName: $single_name" >&2
      return 1
    fi
    if [ -n "$strip_subdir" ] && { [[ "$strip_subdir" == */* ]] || [ "$strip_subdir" = ".." ] || [ "$strip_subdir" = "." ]; }; then
      echo "sandbox-stage-inputs: refusing unsafe stripSubdir: $strip_subdir" >&2
      return 1
    fi

    local src="$inputs_dir/$from"
    if [ -e "$src" ] || [ -L "$src" ]; then
      _sandbox_stage_assert_safe "$src" || return 1

      if [ -n "$to" ]; then
        local dest
        case "$to" in
          /*) dest="$to" ;;
          *)
            if [ -z "${HOME:-}" ]; then
              echo "sandbox-stage-inputs: HOME is not set for relative target $to" >&2
              return 1
            fi
            dest="$HOME/$to"
            ;;
        esac

        if [ -d "$src" ]; then
          install -d -m "$dir_mode" "$dest"
          local src_dir="$src"
          if [ -n "$strip_subdir" ] && [ -d "$src/$strip_subdir" ]; then
            src_dir="$src/$strip_subdir"
          fi
          local rel parent
          while IFS= read -r -d '' rel; do
            rel="${rel#./}"
            [ -n "$rel" ] || continue
            if [ -d "$src_dir/$rel" ]; then
              install -d -m "$dir_mode" "$dest/$rel"
            elif [ -f "$src_dir/$rel" ]; then
              parent="$(dirname "$dest/$rel")"
              install -d -m "$dir_mode" "$parent"
              if [ "$force" = "1" ] || [ ! -e "$dest/$rel" ]; then
                install -m "$mode" "$src_dir/$rel" "$dest/$rel"
              fi
            fi
          done < <(cd "$src_dir" && find . -mindepth 1 -print0)
        else
          local dst_file
          if [ -n "$single_name" ]; then
            install -d -m "$dir_mode" "$dest"
            dst_file="$dest/$single_name"
          else
            install -d -m "$dir_mode" "$(dirname "$dest")"
            dst_file="$dest"
          fi
          if [ "$force" = "1" ] || [ ! -e "$dst_file" ]; then
            install -m "$mode" "$src" "$dst_file"
          fi
        fi
      fi

      local kv ek ev
      while IFS= read -r kv; do
        [ -n "$kv" ] || continue
        ek="${kv%%=*}"
        ev="${kv#*=}"
        # Strict POSIX identifier guard before indirect expansion `${!ek}` (prevents bash array cmd-subst).
        if [[ ! "$ek" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
          echo "sandbox-stage-inputs: refusing invalid env var name: $ek" >&2
          return 1
        fi
        ev="${ev//\{input_path\}/$src}"
        if [ -z "${!ek:-}" ]; then
          export "$ek=$ev"
        fi
      done < <(jq -r ".[$idx].envOnPresent // {} | to_entries[] | \"\(.key)=\(.value)\"" "$spec_file")
    fi

    idx=$((idx + 1))
  done
}

if (return 0 2>/dev/null); then
  _sandbox_stage_main
else
  set -euo pipefail
  _sandbox_stage_main
fi
