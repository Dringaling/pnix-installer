#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0
# pnix-install.sh - Download, verify, and install or upgrade pnix from GitHub Releases.
set -Eeuo pipefail

TMP_DL=""
STAGE_DIR=""

cleanup() {
  if [ -n "${TMP_DL:-}" ] && [ -d "$TMP_DL" ]; then
    rm -rf "$TMP_DL"
  fi
  if [ -n "${STAGE_DIR:-}" ] && [ -d "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR"
  fi
}
trap cleanup EXIT

log_info() {
  printf '[INFO] %s\n' "$*"
}

log_warn() {
  printf '[WARN] %s\n' "$*" >&2
}

log_err() {
  printf '[ERROR] %s\n' "$*" >&2
}

install_usage() {
  cat << 'EOF'
Usage: pnix-install.sh [OPTIONS]

Download, verify (.sha256), and install or upgrade pnix from GitHub Releases.
Defaults to user-space installation (~/.local/share/pnix and ~/.local/bin)
without requiring root privileges.

Options:
  --user             Install in user-space (~/.local/share/pnix, default).
  --system           Install system-wide (${DESTDIR}${PREFIX}/share/pnix, requires root).
  --prefix DIR       System prefix for --system (default: /usr/local).
  --version TAG      Install a specific release tag (e.g. v0.1.0; default: latest).
  --arch ARCH        Target CPU architecture (default: uname -m).
  --no-rc            Do not modify shell rc files (.bashrc, .zshrc, .profile).
  --no-configure     Skip display language and default editor prompts.
  --lang CODE        Set display language without prompting (e.g. en, vi).
  --editor CMD       Set default editor without prompting (e.g. @bundled, nvim, auto).
  -n, --no-prompt    Never prompt; use safe non-interactive defaults.
  -h, --help         Show this help message.

Environment overrides:
  PNIX_RELEASE_REPO      GitHub owner/repo hosting releases (default: Dringaling/pnix).
  PNIX_RELEASE_BASE_URL  Download base URL (default: https://github.com/<repo>/releases/download).
  PNIX_RELEASE_API_URL   GitHub API latest release URL.
  PNIX_INSTALL_ROOT      Override target root directory (~/.local/share/pnix).
EOF
}

current_uid() {
  printf '%s\n' "${PNIX_FAKE_UID:-$(id -u)}"
}

tty_usable() {
  local tty_path="$1"
  [ -n "$tty_path" ] || return 1
  (: < "$tty_path") 2> /dev/null
}

fetch_url() {
  local url="$1" dest="$2"
  if command -v curl > /dev/null 2>&1; then
    curl -fsSL "$url" -o "$dest"
  elif command -v wget > /dev/null 2>&1; then
    wget -qO "$dest" "$url"
  else
    log_err "Neither 'curl' nor 'wget' is available to download ${url}"
    return 1
  fi
}

sha256_file() {
  sha256sum -- "$1" | awk '{print $1}'
}

verify_sha256_pair() {
  local archive="$1" sum_file="$2" label="$3" expected actual
  if [ ! -f "$sum_file" ]; then
    log_err "Checksum file missing for ${label}: ${sum_file}"
    return 1
  fi
  expected="$(awk 'NF >= 1 { print $1; exit }' "$sum_file")"
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    log_err "Invalid SHA-256 format in ${sum_file}"
    return 1
  fi
  actual="$(sha256_file "$archive")"
  if [ "$actual" != "$expected" ]; then
    log_err "SHA-256 checksum mismatch for ${label}: expected ${expected}, got ${actual}"
    return 1
  fi
}

verify_tar_prefix() {
  local archive="$1" prefix="$2" listing line
  if ! listing="$(tar -tzf "$archive" 2> /dev/null)"; then
    log_err "Corrupt or unreadable tar.gz archive: ${archive}"
    return 1
  fi
  if [ -z "$listing" ]; then
    log_err "Archive is empty: ${archive}"
    return 1
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      /* | *'/../'* | *'/..' | '..'*)
        log_err "Unsafe path entry '${line}' in archive ${archive}"
        return 1
        ;;
      "${prefix}/"*) ;;
      *)
        log_err "Unexpected archive entry '${line}' (expected prefix '${prefix}/')"
        return 1
        ;;
    esac
  done <<< "$listing"
}

resolve_latest_tag() {
  local api_url="$1" out_json="${TMP_DL}/latest.json" tag
  if ! fetch_url "$api_url" "$out_json"; then
    log_err "Failed to query latest release from ${api_url}"
    return 1
  fi
  tag="$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$out_json" | head -n 1)"
  if [ -z "$tag" ]; then
    log_err "Could not parse 'tag_name' from ${api_url}"
    return 1
  fi
  printf '%s\n' "$tag"
}

rollback_swap() {
  local cores_dir="$1" cores_prev="$2" profiles_dir="$3" profiles_prev="$4"
  log_warn "Installation step failed; rolling back to previous version..."
  rm -rf "$cores_dir"
  if [ -d "$cores_prev" ]; then
    mv "$cores_prev" "$cores_dir"
  fi
  rm -rf "$profiles_dir"
  if [ -d "$profiles_prev" ]; then
    mv "$profiles_prev" "$profiles_dir"
  fi
}

main() {
  local scope="user"
  local prefix="${PREFIX:-/usr/local}"
  local destdir="${DESTDIR:-}"
  local version_tag=""
  local arch
  arch="$(uname -m)"
  local no_rc=0
  local no_configure=0
  local no_prompt=0
  local -a configure_args=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --user)
        scope="user"
        shift
        ;;
      --system)
        scope="system"
        shift
        ;;
      --prefix)
        [ "$#" -ge 2 ] || {
          log_err "--prefix requires a directory argument"
          exit 2
        }
        prefix="$2"
        shift 2
        ;;
      --version)
        [ "$#" -ge 2 ] || {
          log_err "--version requires a tag argument (e.g. v0.1.0)"
          exit 2
        }
        version_tag="$2"
        shift 2
        ;;
      --arch)
        [ "$#" -ge 2 ] || {
          log_err "--arch requires a value"
          exit 2
        }
        arch="$2"
        shift 2
        ;;
      --no-rc)
        no_rc=1
        shift
        ;;
      --no-configure)
        no_configure=1
        shift
        ;;
      --lang)
        [ "$#" -ge 2 ] || {
          log_err "--lang requires a language code"
          exit 2
        }
        configure_args+=(--lang "$2")
        shift 2
        ;;
      --editor)
        [ "$#" -ge 2 ] || {
          log_err "--editor requires an editor command"
          exit 2
        }
        configure_args+=(--editor "$2")
        shift 2
        ;;
      -n | --no-prompt)
        no_prompt=1
        shift
        ;;
      -h | --help)
        install_usage
        exit 0
        ;;
      *)
        log_err "Unknown option: $1"
        install_usage >&2
        exit 2
        ;;
    esac
  done

  if [ "${PNIX_NO_PROMPT:-0}" = "1" ]; then
    no_prompt=1
  fi

  if [ "$scope" = "system" ] && [ "$(current_uid)" -ne 0 ]; then
    log_err "System-wide installation (--system) requires root privileges."
    log_err "Re-run with sudo or doas, for example:"
    log_err "  curl -fsSL https://raw.githubusercontent.com/Dringaling/pnix-installer/main/pnix-install.sh | sudo bash -s -- --system"
    exit 1
  fi

  local install_root="${PNIX_INSTALL_ROOT:-}"
  if [ -z "$install_root" ]; then
    if [ "$scope" = "user" ]; then
      if [ -z "${HOME:-}" ]; then
        log_err "HOME is not set; cannot determine user installation path"
        exit 1
      fi
      install_root="${HOME}/.local/share/pnix"
    else
      install_root="${destdir}${prefix}/share/pnix"
    fi
  fi

  local repo="${PNIX_RELEASE_REPO:-Dringaling/pnix}"
  local base_url="${PNIX_RELEASE_BASE_URL:-https://github.com/${repo}/releases/download}"
  local api_url="${PNIX_RELEASE_API_URL:-https://api.github.com/repos/${repo}/releases/latest}"
  local tty_path="${PNIX_TTY_PATH:-/dev/tty}"

  TMP_DL="$(mktemp -d)"

  if [ -z "$version_tag" ]; then
    log_info "Checking latest pnix release..."
    version_tag="$(resolve_latest_tag "$api_url")"
  else
    case "$version_tag" in
      v*) ;;
      *) version_tag="v${version_tag}" ;;
    esac
  fi

  if [[ ! "$version_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log_err "Invalid release version '${version_tag}': expected v<major>.<minor>.<patch>"
    exit 1
  fi

  local ver="${version_tag#v}"
  local cores_tar_name="pnix-cores-${ver}-${arch}.tar.gz"
  local profiles_tar_name="pnix-profiles-${ver}.tar.gz"
  local dl_base="${base_url%/}/${version_tag}"

  local cores_tar="${TMP_DL}/${cores_tar_name}"
  local cores_sum="${TMP_DL}/${cores_tar_name}.sha256"
  local profiles_tar="${TMP_DL}/${profiles_tar_name}"
  local profiles_sum="${TMP_DL}/${profiles_tar_name}.sha256"

  log_info "Downloading pnix ${version_tag} (${arch})..."
  fetch_url "${dl_base}/${cores_tar_name}" "$cores_tar" || {
    log_err "Failed to download ${dl_base}/${cores_tar_name}"
    exit 1
  }
  fetch_url "${dl_base}/${cores_tar_name}.sha256" "$cores_sum" || {
    log_err "Failed to download ${dl_base}/${cores_tar_name}.sha256"
    exit 1
  }
  fetch_url "${dl_base}/${profiles_tar_name}" "$profiles_tar" || {
    log_err "Failed to download ${dl_base}/${profiles_tar_name}"
    exit 1
  }
  fetch_url "${dl_base}/${profiles_tar_name}.sha256" "$profiles_sum" || {
    log_err "Failed to download ${dl_base}/${profiles_tar_name}.sha256"
    exit 1
  }

  log_info "Verifying SHA-256 checksums..."
  verify_sha256_pair "$cores_tar" "$cores_sum" "$cores_tar_name"
  verify_sha256_pair "$profiles_tar" "$profiles_sum" "$profiles_tar_name"

  local cores_prefix="pnix-cores-${ver}"
  local profiles_prefix="pnix-profiles-${ver}"
  verify_tar_prefix "$cores_tar" "$cores_prefix"
  verify_tar_prefix "$profiles_tar" "$profiles_prefix"

  mkdir -p "$install_root"
  STAGE_DIR="$(mktemp -d "${install_root}/.staging.XXXXXX")"

  tar -xzf "$cores_tar" -C "$STAGE_DIR"
  tar -xzf "$profiles_tar" -C "$STAGE_DIR"

  local stage_cores="${STAGE_DIR}/${cores_prefix}"
  local stage_profiles="${STAGE_DIR}/${profiles_prefix}"
  local cores_dir="${install_root}/cores"
  local cores_prev="${install_root}/cores.prev"
  local profiles_dir="${install_root}/pnix-profiles"
  local profiles_prev="${install_root}/pnix-profiles.prev"

  if [ ! -f "${stage_cores}/install.sh" ]; then
    log_err "Malformed pnix-cores archive: install.sh is missing"
    exit 1
  fi

  local is_upgrade=0
  if [ -f "${cores_dir}/.pnix.local.config" ]; then
    cp -p "${cores_dir}/.pnix.local.config" "${stage_cores}/.pnix.local.config"
    is_upgrade=1
  fi
  if [ -f "${cores_dir}/.pnix.state" ]; then
    cp -p "${cores_dir}/.pnix.state" "${stage_cores}/.pnix.state"
  fi
  if [ -d "${profiles_dir}/local" ]; then
    rm -rf "${stage_profiles}/local"
    cp -a "${profiles_dir}/local" "${stage_profiles}/local"
  fi

  rm -rf "$cores_prev" "$profiles_prev"
  if [ -d "$cores_dir" ]; then
    mv "$cores_dir" "$cores_prev"
  fi
  mv "$stage_cores" "$cores_dir"

  if [ -d "$profiles_dir" ]; then
    mv "$profiles_dir" "$profiles_prev"
  fi
  mv "$stage_profiles" "$profiles_dir"

  local -a child_args=()
  if [ "$scope" = "user" ]; then
    child_args+=(--user)
  else
    child_args+=(--system --prefix "$prefix")
  fi
  if [ "$no_rc" -eq 1 ]; then
    child_args+=(--no-rc)
  fi
  if [ "${#configure_args[@]}" -gt 0 ]; then
    child_args+=("${configure_args[@]}")
  fi

  local use_tty=0
  if [ "$no_prompt" -eq 0 ] && tty_usable "$tty_path"; then
    use_tty=1
  fi

  if [ "$use_tty" -eq 1 ]; then
    if [ "$no_configure" -eq 1 ] || { [ "$is_upgrade" -eq 1 ] && [ "${#configure_args[@]}" -eq 0 ]; }; then
      child_args+=(--no-configure)
    fi
    if ! DESTDIR="$destdir" PREFIX="$prefix" PNIX_INSTALL_NO_ELEVATE=1 \
      bash "${cores_dir}/install.sh" "${child_args[@]}" < "$tty_path"; then
      rollback_swap "$cores_dir" "$cores_prev" "$profiles_dir" "$profiles_prev"
      exit 1
    fi
  else
    child_args+=(--no-prompt)
    if [ "${#configure_args[@]}" -eq 0 ]; then
      child_args+=(--no-configure)
    fi
    if ! DESTDIR="$destdir" PREFIX="$prefix" PNIX_INSTALL_NO_ELEVATE=1 PNIX_NO_PROMPT=1 \
      bash "${cores_dir}/install.sh" "${child_args[@]}" < /dev/null; then
      rollback_swap "$cores_dir" "$cores_prev" "$profiles_dir" "$profiles_prev"
      exit 1
    fi
  fi

  rm -rf "$profiles_prev"
  log_info "pnix ${version_tag} installed in ${install_root}"
  log_info "To upgrade later, re-run pnix-install.sh."
}

main "$@"
