#!/usr/bin/env bash
#
# Bump nix/nvfetcher.toml pins to the Meta-stack commits recorded on another git
# ref (default: origin/main).
#
# OpenR's source of truth for each dependency commit is
#   build/deps/github_hashes/<owner>/<repo>-rev.txt   ("Subproject commit <sha>")
# This script reads the <owner>/<repo> for each pin straight from the toml's own
# `fetch.github` line, so the dependency list stays data-driven: pins that are
# added to / removed from nvfetcher.toml are handled automatically, and only the
# `src.manual` value is rewritten (comments and formatting are preserved).
#
# Usage:
#   nix/update-pins.sh [GIT_REF] [--regen]
#     GIT_REF   ref to read hashes from          (default: origin/main)
#     --regen   also run nvfetcher to refresh nix/_sources after bumping
#
set -euo pipefail

ref="origin/main"
regen=0
for arg in "$@"; do
  case "$arg" in
    --regen) regen=1 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *) ref="$arg" ;;
  esac
done

repo_root=$(git rev-parse --show-toplevel)
toml="$repo_root/nix/nvfetcher.toml"

git -C "$repo_root" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null \
  || { echo "error: git ref '$ref' not found (try: git fetch)" >&2; exit 1; }

# All progress/diagnostic output goes to stderr: stdout inside the rewrite loop
# below is redirected into the new toml, so anything echoed there would be
# injected into the file.
echo "Reading dependency hashes from ${ref} ($(git -C "$repo_root" rev-parse --short "$ref"))" >&2

# Pass 1: map each [section] to its `fetch.github` "owner/repo". The `|| [[ -n
# $line ]]` keeps the final line even when the file has no trailing newline.
declare -A repo_of
section=""
while IFS= read -r line || [[ -n $line ]]; do
  if [[ $line =~ ^\[([A-Za-z0-9_.-]+)\][[:space:]]*$ ]]; then
    section="${BASH_REMATCH[1]}"
  elif [[ $line =~ ^[[:space:]]*fetch\.github[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]]; then
    repo_of["$section"]="${BASH_REMATCH[1]}"
  fi
done < "$toml"

# Pass 2: rewrite each `src.manual` value with the sha read from the chosen ref.
tmp=$(mktemp)
changed=0
section=""
while IFS= read -r line || [[ -n $line ]]; do
  if [[ $line =~ ^\[([A-Za-z0-9_.-]+)\][[:space:]]*$ ]]; then
    section="${BASH_REMATCH[1]}"
  elif [[ $line =~ ^([[:space:]]*src\.manual[[:space:]]*=[[:space:]]*\")([0-9a-fA-F]+)(\".*)$ ]]; then
    prefix="${BASH_REMATCH[1]}"; old="${BASH_REMATCH[2]}"; suffix="${BASH_REMATCH[3]}"
    repo="${repo_of[$section]:-}"
    [[ -n $repo ]] || { echo "error: [$section] has src.manual but no fetch.github" >&2; exit 1; }
    raw=$(git -C "$repo_root" show "${ref}:build/deps/github_hashes/${repo}-rev.txt") \
      || { echo "error: ${repo}-rev.txt missing on ${ref}" >&2; exit 1; }
    sha=${raw##* }   # "Subproject commit <sha>" -> <sha>
    [[ $sha =~ ^[0-9a-fA-F]{40}$ ]] || { echo "error: unexpected hash for ${repo}: '${sha}'" >&2; exit 1; }
    if [[ $sha != "$old" ]]; then
      printf '  %-10s %s -> %s\n' "$section" "${old:0:12}" "${sha:0:12}" >&2
      changed=$((changed + 1))
    fi
    line="${prefix}${sha}${suffix}"
  fi
  printf '%s\n' "$line"
done < "$toml" > "$tmp"

cat "$tmp" > "$toml"   # overwrite in place to keep the original file's mode
rm -f "$tmp"

if [[ $changed -eq 0 ]]; then
  echo "Already up to date with ${ref}." >&2
else
  echo "Bumped ${changed} pin(s) in nix/nvfetcher.toml." >&2
fi

if [[ $regen -eq 1 ]]; then
  echo "Regenerating nix/_sources via nvfetcher ..." >&2
  ( cd "$repo_root" && nix run nixpkgs#nvfetcher -- -c nix/nvfetcher.toml -o nix/_sources )
elif [[ $changed -ne 0 ]]; then
  echo "Next: nix run nixpkgs#nvfetcher -- -c nix/nvfetcher.toml -o nix/_sources" >&2
fi
