#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0
# pnix-install.sh - Download, verify, and install or upgrade pnix from GitHub Releases.
set -Eeuo pipefail

if [ -n "${BASH_SOURCE[0]:-}" ]; then
  SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
else
  SCRIPT_DIR="$PWD"
fi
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

Download, verify (.sha256), and install or upgrade pnix from GitHub Releases
into user-space XDG directories (${XDG_DATA_HOME:-~/.local/share}/pnix and
~/.local/bin) without requiring root privileges.

Options:
  --user             Accepted for compatibility (user-space is the only scope).
  --version TAG      Install a specific release tag (e.g. v0.1.0; default: latest).
  --arch ARCH        Target CPU architecture (default: uname -m).
  --from-source      Clone/use git checkouts, verify vendor binaries, and install from source.
  --source-dir DIR   Directory for pnix-cores & pnix-profiles checkouts (with --from-source).
  --link             Symlink ~/.local/share/pnix/{cores,pnix-profiles} (default for --from-source).
  --copy             Copy source checkouts into ~/.local/share/pnix (with --from-source).
  --vendor-dir DIR   Local vendor cache directory (<dir>/<tool>/<arch>/<tool>).
  --vendor-lock FILE Path to vendor-lock.tsv (default: ./vendor-lock.tsv).
  --offline          Do not download vendor binaries; require verified local cache.
  --with-fonts       Also download/stage optional terminal fonts from vendor-lock.tsv.
  --fetch-vendor-only Verify and populate cores/vendor/ without running install.sh.
  --local-dir DIR    Use DIR for local profiles (symlinked at ~/.config/pnix/local).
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
  PNIX_SOURCE_DIR        Override default --source-dir (~/.local/share/pnix-src).
  PNIX_CORES_REPO_URL    Override git URL for pnix-cores (with --from-source).
  PNIX_PROFILES_REPO_URL Override git URL for pnix-profiles (with --from-source).
  PNIX_VENDOR_DIR        Override --vendor-dir for vendor binary cache.
  PNIX_VENDOR_LOCK       Override --vendor-lock path.
  PNIX_VENDOR_LOCK_URL   Fallback URL for vendor-lock.tsv when running piped --from-source.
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

lookup_vendor_lock() {
  local lock_file="$1" tool="$2" arch="$3"
  [ -f "$lock_file" ] || return 1
  awk -F'\t' -v t="$tool" -v a="$arch" '
    /^[[:space:]]*(#|$)/ { next }
    $1 == t && $2 == a {
      printf "%s\t%s\t%s\t%s\t%s\n", $3, $4, $5, $6, $7
      found = 1
      exit
    }
    END { if (!found) exit 1 }
  ' "$lock_file"
}

prepare_source_repo() {
  local url="$1" dest_dir="$2" tag="$3" label="$4"
  if [ -e "$dest_dir" ]; then
    if ! git -C "$dest_dir" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
      log_err "${label} path exists but is not a git repository: ${dest_dir}"
      return 1
    fi
    if [ -n "$(git -C "$dest_dir" status --porcelain)" ]; then
      log_err "${label} working tree is dirty (${dest_dir}); commit or stash changes before running --from-source"
      return 1
    fi
    log_info "Using existing clean ${label} checkout at ${dest_dir}"
    return 0
  fi

  mkdir -p "$(dirname "$dest_dir")"
  log_info "Cloning ${label} from ${url} into ${dest_dir}..."
  if [ -n "$tag" ]; then
    git clone --quiet "$url" "$dest_dir"
    git -C "$dest_dir" checkout --quiet -B main "${tag}^{commit}"
  else
    git clone --quiet "$url" "$dest_dir"
  fi
}

stage_verified_vendor() {
  local cores_dir="$1" arch="$2" lock_file="$3" vendor_cache="$4" offline="$5" with_fonts="$6"
  local stage_vendor="${TMP_DL}/vendor-stage"
  local tool row ver archive_sha bin_sha member url candidate actual_sha dl_dir dl_archive extract_dir
  local -a required_tools=(gum fzf micro)

  if [ ! -f "$lock_file" ]; then
    log_err "Vendor lock file not found: ${lock_file}"
    return 1
  fi

  mkdir -p "$stage_vendor"
  for tool in "${required_tools[@]}"; do
    if ! row="$(lookup_vendor_lock "$lock_file" "$tool" "$arch")"; then
      log_err "Vendor lock entry missing for ${tool} (${arch}) in ${lock_file}"
      return 1
    fi
    IFS=$'\t' read -r ver archive_sha bin_sha member url <<< "$row"

    candidate=""
    if [ -n "$vendor_cache" ] && [ -f "${vendor_cache}/${tool}/${arch}/${tool}" ]; then
      candidate="${vendor_cache}/${tool}/${arch}/${tool}"
    elif [ -f "${cores_dir}/vendor/${tool}/${arch}/${tool}" ]; then
      candidate="${cores_dir}/vendor/${tool}/${arch}/${tool}"
    fi

    if [ -n "$candidate" ]; then
      actual_sha="$(sha256_file "$candidate")"
      if [ "$actual_sha" != "$bin_sha" ]; then
        log_err "Binary SHA-256 mismatch for ${tool} (${arch}) at ${candidate}: expected ${bin_sha}, got ${actual_sha}"
        return 1
      fi
    else
      if [ "$offline" -eq 1 ]; then
        log_err "Missing cached vendor binary for ${tool} (${arch}) in --offline mode"
        return 1
      fi
      dl_dir="${TMP_DL}/dl-${arch}-${tool}"
      extract_dir="${dl_dir}/extract"
      dl_archive="${dl_dir}/archive.tar.gz"
      mkdir -p "$extract_dir"
      log_info "Downloading ${tool} ${ver} (${arch})..."
      if ! fetch_url "$url" "$dl_archive"; then
        log_err "Failed to download ${tool} from ${url}"
        return 1
      fi
      actual_sha="$(sha256_file "$dl_archive")"
      if [ "$actual_sha" != "$archive_sha" ]; then
        log_err "Archive SHA-256 mismatch for ${tool} (${arch}): expected ${archive_sha}, got ${actual_sha}"
        return 1
      fi
      if ! tar -xzf "$dl_archive" -C "$extract_dir" "$member"; then
        log_err "Failed to extract '${member}' from ${tool} archive"
        return 1
      fi
      candidate="${extract_dir}/${member}"
      if [ ! -f "$candidate" ]; then
        log_err "Extracted vendor binary not found: ${candidate}"
        return 1
      fi
      actual_sha="$(sha256_file "$candidate")"
      if [ "$actual_sha" != "$bin_sha" ]; then
        log_err "Binary SHA-256 mismatch for ${tool} (${arch}): expected ${bin_sha}, got ${actual_sha}"
        return 1
      fi
    fi

    mkdir -p "${stage_vendor}/${tool}/${arch}"
    cp -- "$candidate" "${stage_vendor}/${tool}/${arch}/${tool}"
    chmod 0755 "${stage_vendor}/${tool}/${arch}/${tool}"
  done

  # Optional arch-independent fonts.
  local f_tool f_arch f_ver f_arc_sha f_file_sha f_member f_url base f_cand dl_font
  while IFS=$'\t' read -r f_tool f_arch f_ver f_arc_sha f_file_sha f_member f_url; do
    case "$f_tool" in
      '' | '#'*) continue ;;
    esac
    [ "$f_arch" = "noarch" ] || continue
    base="$(basename "$f_member")"
    f_cand=""
    if [ -n "$vendor_cache" ] && [ -f "${vendor_cache}/fonts/${base}" ]; then
      f_cand="${vendor_cache}/fonts/${base}"
    elif [ -f "${cores_dir}/vendor/fonts/${base}" ]; then
      f_cand="${cores_dir}/vendor/fonts/${base}"
    fi

    if [ -n "$f_cand" ]; then
      actual_sha="$(sha256_file "$f_cand")"
      if [ "$actual_sha" != "$f_file_sha" ]; then
        log_err "Font SHA-256 mismatch for ${f_tool} at ${f_cand}: expected ${f_file_sha}, got ${actual_sha}"
        return 1
      fi
    elif [ "$with_fonts" -eq 1 ]; then
      if [ "$offline" -eq 1 ]; then
        log_err "Missing cached font ${base} in --offline mode"
        return 1
      fi
      dl_dir="${TMP_DL}/dl-font-${f_tool}"
      dl_font="${dl_dir}/download"
      mkdir -p "$dl_dir"
      log_info "Downloading font ${f_tool} ${f_ver}..."
      if ! fetch_url "$f_url" "$dl_font"; then
        log_err "Failed to download font ${f_tool} from ${f_url}"
        return 1
      fi
      actual_sha="$(sha256_file "$dl_font")"
      if [ "$actual_sha" != "$f_arc_sha" ]; then
        log_err "Font archive SHA-256 mismatch for ${f_tool}: expected ${f_arc_sha}, got ${actual_sha}"
        return 1
      fi
      case "$f_url" in
        *.zip)
          if command -v unzip > /dev/null 2>&1; then
            unzip -o -q -j "$dl_font" "$f_member" -d "$dl_dir"
          else
            python3 -c 'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); open(sys.argv[3],"wb").write(z.read(sys.argv[2]))' \
              "$dl_font" "$f_member" "${dl_dir}/${base}"
          fi
          f_cand="${dl_dir}/${base}"
          ;;
        *)
          f_cand="$dl_font"
          ;;
      esac
      actual_sha="$(sha256_file "$f_cand")"
      if [ "$actual_sha" != "$f_file_sha" ]; then
        log_err "Font SHA-256 mismatch for ${f_tool}: expected ${f_file_sha}, got ${actual_sha}"
        return 1
      fi
    else
      continue
    fi

    mkdir -p "${stage_vendor}/fonts"
    cp -- "$f_cand" "${stage_vendor}/fonts/${base}"
    chmod 0644 "${stage_vendor}/fonts/${base}"
  done < "$lock_file"

  # Commit verified vendor files only after all checks succeeded.
  for tool in "${required_tools[@]}"; do
    mkdir -p "${cores_dir}/vendor/${tool}/${arch}"
    mv -f "${stage_vendor}/${tool}/${arch}/${tool}" "${cores_dir}/vendor/${tool}/${arch}/${tool}"
  done
  if [ -d "${stage_vendor}/fonts" ]; then
    mkdir -p "${cores_dir}/vendor/fonts"
    for f_cand in "${stage_vendor}/fonts/"*; do
      [ -f "$f_cand" ] || continue
      mv -f "$f_cand" "${cores_dir}/vendor/fonts/$(basename "$f_cand")"
    done
  fi
}

run_from_source() {
  local install_root="$1" arch="$2" version_tag="$3" source_dir="$4"
  local source_mode="$5" vendor_cache="$6" lock_file="$7" offline="$8" with_fonts="$9"
  local fetch_vendor_only="${10}" local_dir_arg="${11}" no_rc="${12}" no_configure="${13}"
  local no_prompt="${14}" tty_path="${15}"
  shift 15
  local -a configure_args=("$@")

  if [ -z "$source_dir" ]; then
    source_dir="${PNIX_SOURCE_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/pnix-src}"
  fi
  if [ -z "$vendor_cache" ]; then
    vendor_cache="${PNIX_VENDOR_DIR:-}"
  fi
  if [ -z "$lock_file" ]; then
    if [ -n "${PNIX_VENDOR_LOCK:-}" ]; then
      lock_file="$PNIX_VENDOR_LOCK"
    elif [ -f "${SCRIPT_DIR}/vendor-lock.tsv" ]; then
      lock_file="${SCRIPT_DIR}/vendor-lock.tsv"
    elif [ "$offline" -eq 0 ]; then
      local lock_url="${PNIX_VENDOR_LOCK_URL:-https://raw.githubusercontent.com/Dringaling/pnix-installer/main/vendor-lock.tsv}"
      lock_file="${TMP_DL}/vendor-lock.tsv"
      log_info "Downloading vendor-lock.tsv from ${lock_url}..."
      if ! fetch_url "$lock_url" "$lock_file"; then
        log_err "Failed to download vendor-lock.tsv from ${lock_url}"
        return 1
      fi
    else
      lock_file="${SCRIPT_DIR}/vendor-lock.tsv"
    fi
  fi

  if [ -n "$version_tag" ]; then
    case "$version_tag" in
      v*) ;;
      *) version_tag="v${version_tag}" ;;
    esac
  fi

  local cores_dir="${source_dir}/pnix-cores"
  if [ ! -e "$cores_dir" ] && [ -e "${source_dir}/cores" ]; then
    cores_dir="${source_dir}/cores"
  fi
  local profiles_dir="${source_dir}/pnix-profiles"

  local cores_url="${PNIX_CORES_REPO_URL:-https://github.com/Dringaling/pnix.git}"
  local profiles_url="${PNIX_PROFILES_REPO_URL:-https://github.com/Dringaling/pnix-profiles.git}"

  prepare_source_repo "$cores_url" "$cores_dir" "$version_tag" "pnix-cores"
  prepare_source_repo "$profiles_url" "$profiles_dir" "$version_tag" "pnix-profiles"

  stage_verified_vendor "$cores_dir" "$arch" "$lock_file" "$vendor_cache" "$offline" "$with_fonts"

  if [ -f "${cores_dir}/core/go.mod" ] && [ ! -x "${cores_dir}/libexec/pnix-core" ]; then
    if command -v go > /dev/null 2>&1; then
      log_info "Building libexec/pnix-core from source..."
      make -C "$cores_dir" build-core
    else
      log_warn "'go' not found in PATH; skipping libexec/pnix-core build (install 'pnix-dev' and run 'make build-core')."
    fi
  fi

  if [ "$fetch_vendor_only" -eq 1 ]; then
    log_info "Vendor binaries verified in ${cores_dir}/vendor"
    return 0
  fi

  if [ ! -f "${cores_dir}/install.sh" ]; then
    log_err "Missing install.sh in ${cores_dir}"
    return 1
  fi

  local -a child_args=("--${source_mode}")
  if [ -n "$local_dir_arg" ]; then
    child_args+=(--local-dir "$local_dir_arg")
  fi
  if [ "$no_rc" -eq 1 ]; then
    child_args+=(--no-rc)
  fi
  if [ "${#configure_args[@]}" -gt 0 ]; then
    child_args+=("${configure_args[@]}")
  fi

  local is_upgrade=0
  local cfg_file="${PNIX_CONFIG_FILE:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/pnix/config}"
  if [ -d "${install_root}/cores" ] || [ -L "${install_root}/cores" ] || [ -f "$cfg_file" ]; then
    is_upgrade=1
  fi

  local use_tty=0
  if [ "$no_prompt" -eq 0 ] && tty_usable "$tty_path"; then
    use_tty=1
  fi

  if [ "$use_tty" -eq 1 ]; then
    if [ "$no_configure" -eq 1 ] || { [ "$is_upgrade" -eq 1 ] && [ "${#configure_args[@]}" -eq 0 ]; }; then
      child_args+=(--no-configure)
    fi
    PNIX_INSTALL_ROOT="$install_root" PNIX_PROFILES_ROOT="$profiles_dir" \
      bash "${cores_dir}/install.sh" "${child_args[@]}" < "$tty_path"
  else
    child_args+=(--no-prompt)
    if [ "${#configure_args[@]}" -eq 0 ]; then
      child_args+=(--no-configure)
    fi
    PNIX_INSTALL_ROOT="$install_root" PNIX_PROFILES_ROOT="$profiles_dir" PNIX_NO_PROMPT=1 \
      bash "${cores_dir}/install.sh" "${child_args[@]}" < /dev/null
  fi

  log_info "pnix installed from source (${source_mode}) in ${install_root}"
}

main() {
  local version_tag=""
  local arch
  arch="$(uname -m)"
  local local_dir_arg=""
  local no_rc=0
  local no_configure=0
  local no_prompt=0
  local from_source=0
  local source_dir=""
  local source_mode=""
  local vendor_dir_arg=""
  local vendor_lock_arg=""
  local offline=0
  local with_fonts=0
  local fetch_vendor_only=0
  local -a configure_args=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --user)
        shift
        ;;
      --system | --prefix)
        log_err "System-wide installation (--system / --prefix) is no longer supported; pnix installs per-user under XDG directories."
        exit 2
        ;;
      --local-dir)
        [ "$#" -ge 2 ] || {
          log_err "--local-dir requires a directory argument"
          exit 2
        }
        local_dir_arg="$2"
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
      --from-source)
        from_source=1
        shift
        ;;
      --source-dir)
        [ "$#" -ge 2 ] || {
          log_err "--source-dir requires a directory argument"
          exit 2
        }
        source_dir="$2"
        shift 2
        ;;
      --link)
        if [ "$source_mode" = "copy" ]; then
          log_err "Cannot combine --link and --copy"
          exit 2
        fi
        source_mode="link"
        shift
        ;;
      --copy)
        if [ "$source_mode" = "link" ]; then
          log_err "Cannot combine --link and --copy"
          exit 2
        fi
        source_mode="copy"
        shift
        ;;
      --vendor-dir)
        [ "$#" -ge 2 ] || {
          log_err "--vendor-dir requires a directory argument"
          exit 2
        }
        vendor_dir_arg="$2"
        shift 2
        ;;
      --vendor-lock)
        [ "$#" -ge 2 ] || {
          log_err "--vendor-lock requires a file argument"
          exit 2
        }
        vendor_lock_arg="$2"
        shift 2
        ;;
      --offline)
        offline=1
        shift
        ;;
      --with-fonts)
        with_fonts=1
        shift
        ;;
      --fetch-vendor-only)
        fetch_vendor_only=1
        shift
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

  if [ "$(current_uid)" -eq 0 ] && [ "${PNIX_ALLOW_ROOT:-0}" != "1" ]; then
    log_err "Refusing to run as root: pnix installs per-user under XDG directories."
    log_err "Run as your normal user (or set PNIX_ALLOW_ROOT=1 in disposable containers)."
    exit 1
  fi

  local install_root="${PNIX_INSTALL_ROOT:-}"
  if [ -z "$install_root" ]; then
    if [ -n "${XDG_DATA_HOME:-}" ]; then
      install_root="${XDG_DATA_HOME%/}/pnix"
    else
      if [ -z "${HOME:-}" ]; then
        log_err "HOME is not set; cannot determine user installation path"
        exit 1
      fi
      install_root="${HOME}/.local/share/pnix"
    fi
  fi

  local repo="${PNIX_RELEASE_REPO:-Dringaling/pnix}"
  local base_url="${PNIX_RELEASE_BASE_URL:-https://github.com/${repo}/releases/download}"
  local api_url="${PNIX_RELEASE_API_URL:-https://api.github.com/repos/${repo}/releases/latest}"
  local tty_path="${PNIX_TTY_PATH:-/dev/tty}"

  if [ "$from_source" -eq 0 ] && { [ -n "$source_dir" ] || [ -n "$source_mode" ] || [ "$offline" -eq 1 ] || [ "$fetch_vendor_only" -eq 1 ]; }; then
    log_err "--source-dir, --link, --copy, --offline, and --fetch-vendor-only require --from-source"
    exit 2
  fi

  TMP_DL="$(mktemp -d)"

  if [ "$from_source" -eq 1 ]; then
    if [ -z "$source_mode" ]; then
      source_mode="link"
    fi
    run_from_source \
      "$install_root" "$arch" "$version_tag" "$source_dir" \
      "$source_mode" "$vendor_dir_arg" "$vendor_lock_arg" "$offline" "$with_fonts" \
      "$fetch_vendor_only" "$local_dir_arg" "$no_rc" "$no_configure" \
      "$no_prompt" "$tty_path" "${configure_args[@]}"
    return 0
  fi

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
  local cfg_file="${PNIX_CONFIG_FILE:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/pnix/config}"
  if [ -d "$cores_dir" ] || [ -f "$cfg_file" ]; then
    is_upgrade=1
  fi
  chmod -R u+rwX "$stage_cores" "$stage_profiles" 2> /dev/null || true

  rm -rf "$cores_prev" "$profiles_prev"
  if [ -L "$cores_dir" ]; then
    rm -f "$cores_dir"
  elif [ -d "$cores_dir" ]; then
    mv "$cores_dir" "$cores_prev"
  fi
  mv "$stage_cores" "$cores_dir"

  if [ -L "$profiles_dir" ]; then
    rm -f "$profiles_dir"
  elif [ -d "$profiles_dir" ]; then
    mv "$profiles_dir" "$profiles_prev"
  fi
  mv "$stage_profiles" "$profiles_dir"

  local -a child_args=()
  if [ -n "$local_dir_arg" ]; then
    child_args+=(--local-dir "$local_dir_arg")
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
    if ! PNIX_INSTALL_ROOT="$install_root" \
      bash "${cores_dir}/install.sh" "${child_args[@]}" < "$tty_path"; then
      rollback_swap "$cores_dir" "$cores_prev" "$profiles_dir" "$profiles_prev"
      exit 1
    fi
  else
    child_args+=(--no-prompt)
    if [ "${#configure_args[@]}" -eq 0 ]; then
      child_args+=(--no-configure)
    fi
    if ! PNIX_INSTALL_ROOT="$install_root" PNIX_NO_PROMPT=1 \
      bash "${cores_dir}/install.sh" "${child_args[@]}" < /dev/null; then
      rollback_swap "$cores_dir" "$cores_prev" "$profiles_dir" "$profiles_prev"
      exit 1
    fi
  fi

  rm -rf "$cores_prev" "$profiles_prev"
  log_info "pnix ${version_tag} installed in ${install_root}"
  log_info "To upgrade later, re-run pnix-install.sh."
}

main "$@"
