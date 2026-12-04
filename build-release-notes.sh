#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0
# build-release-notes.sh - Merge versioned CHANGELOG.md entries from pnix-cores
# and pnix-profiles into a single GitHub Release notes Markdown document.
set -Eeuo pipefail

CORES_TAG=""
PROFILES_TAG=""
CORES_CHANGELOG=""
PROFILES_CHANGELOG=""
INCLUDE_PROFILES_NOTES=0
OUT_FILE=""

usage() {
  cat << 'EOF'
Usage: build-release-notes.sh --cores-tag TAG --cores-changelog FILE [OPTIONS]

Extract and merge Keep-a-Changelog sections from pnix-cores and pnix-profiles
into a combined Release Notes document.

Options:
  --cores-tag TAG            Release tag for pnix-cores (e.g. v0.1.0).
  --profiles-tag TAG         Release tag for pnix-profiles (optional).
  --cores-changelog FILE     Path to pnix-cores/CHANGELOG.md.
  --profiles-changelog FILE  Path to pnix-profiles/CHANGELOG.md (optional).
  --include-profiles-notes   Include profiles section even when profiles-tag differs from cores-tag.
  --out FILE                 Write notes to FILE (default: stdout).
  -h, --help                 Show this help message.
EOF
}

log_err() {
  printf '[ERROR] %s\n' "$*" >&2
}

# Extract the Markdown body under "## [<ver>]" (ignoring leading/trailing blanks
# and single-line HTML comments). Prints empty output if not found or empty.
extract_version_section() {
  local file="$1" tag="$2" ver
  ver="${tag#v}"
  [ -f "$file" ] || return 0
  awk -v ver="$ver" '
    BEGIN { in_sec = 0; n = 0 }
    /^## \[/ {
      if (in_sec) exit
      prefix = "## [" ver "]"
      if (index($0, prefix) == 1) {
        rest = substr($0, length(prefix) + 1)
        if (rest == "" || rest ~ /^[[:space:]]+-/) {
          in_sec = 1
          next
        }
      }
    }
    in_sec {
      if ($0 ~ /^<!--.*-->$/) next
      lines[++n] = $0
    }
    END {
      start = 1
      while (start <= n && lines[start] ~ /^[[:space:]]*$/) start++
      end = n
      while (end >= start && lines[end] ~ /^[[:space:]]*$/) end--
      for (i = start; i <= end; i++) {
        print lines[i]
      }
    }
  ' "$file"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cores-tag)
      [ "$#" -ge 2 ] || {
        log_err "--cores-tag requires a value"
        exit 2
      }
      CORES_TAG="$2"
      shift 2
      ;;
    --profiles-tag)
      [ "$#" -ge 2 ] || {
        log_err "--profiles-tag requires a value"
        exit 2
      }
      PROFILES_TAG="$2"
      shift 2
      ;;
    --cores-changelog)
      [ "$#" -ge 2 ] || {
        log_err "--cores-changelog requires a value"
        exit 2
      }
      CORES_CHANGELOG="$2"
      shift 2
      ;;
    --profiles-changelog)
      [ "$#" -ge 2 ] || {
        log_err "--profiles-changelog requires a value"
        exit 2
      }
      PROFILES_CHANGELOG="$2"
      shift 2
      ;;
    --include-profiles-notes)
      INCLUDE_PROFILES_NOTES=1
      shift
      ;;
    --out)
      [ "$#" -ge 2 ] || {
        log_err "--out requires a value"
        exit 2
      }
      OUT_FILE="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      log_err "Unknown option: $1"
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$CORES_TAG" ] || [ -z "$CORES_CHANGELOG" ]; then
  log_err "--cores-tag and --cores-changelog are required"
  usage >&2
  exit 2
fi

if [ ! -f "$CORES_CHANGELOG" ]; then
  log_err "Cores changelog not found: ${CORES_CHANGELOG}"
  exit 1
fi

cores_notes="$(extract_version_section "$CORES_CHANGELOG" "$CORES_TAG")"
profiles_notes=""
if [ -n "$PROFILES_TAG" ] && [ -n "$PROFILES_CHANGELOG" ] && [ -f "$PROFILES_CHANGELOG" ]; then
  if [ "$PROFILES_TAG" = "$CORES_TAG" ] || [ "$INCLUDE_PROFILES_NOTES" -eq 1 ]; then
    profiles_notes="$(extract_version_section "$PROFILES_CHANGELOG" "$PROFILES_TAG")"
  fi
fi

# shellcheck disable=SC2016 # literal Markdown backticks in printf templates
render_notes() {
  printf '# pnix %s\n\n' "$CORES_TAG"
  printf '| Component | Version |\n'
  printf '| --- | --- |\n'
  printf '| `pnix-cores` | `%s` |\n' "$CORES_TAG"
  if [ -n "$PROFILES_TAG" ]; then
    if [ -n "$profiles_notes" ]; then
      printf '| `pnix-profiles` | `%s` |\n' "$PROFILES_TAG"
    else
      printf '| `pnix-profiles` | `%s` *(unchanged)* |\n' "$PROFILES_TAG"
    fi
  fi
  printf '\n'

  printf '## Core (`pnix-cores`)\n\n'
  if [ -n "$cores_notes" ]; then
    printf '%s\n' "$cores_notes"
  else
    printf '_See commit history for details._\n'
  fi

  if [ -n "$profiles_notes" ]; then
    printf '\n## Profiles (`pnix-profiles`)\n\n'
    printf '%s\n' "$profiles_notes"
  fi

  printf '\n## Quick install\n\n'
  printf '```sh\n'
  printf 'curl -fsSL https://raw.githubusercontent.com/Dringaling/pnix-installer/main/pnix-install.sh | bash -s -- --version %s\n' "$CORES_TAG"
  printf '```\n\n'
  printf 'Or download the all-in-one bundle `pnix-%s-<arch>.tar.gz`, verify with `sha256sum -c *.sha256`, extract into `~/.local/share/pnix` (`--strip-components=1`), and run `~/.local/share/pnix/install.sh`.\n' "${CORES_TAG#v}"
}

if [ -n "$OUT_FILE" ]; then
  mkdir -p "$(dirname "$OUT_FILE")"
  render_notes > "$OUT_FILE"
else
  render_notes
fi
