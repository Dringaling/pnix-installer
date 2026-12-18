#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0
# build-release.sh - Build reproducible release archives for pnix-cores and pnix-profiles.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CORES_TAG=""
PROFILES_TAG=""
ARCH="$(uname -m)"
OUT_DIR="${SCRIPT_DIR}/dist"
CORES_REPO="${SCRIPT_DIR}/../pnix-cores"
PROFILES_REPO="${SCRIPT_DIR}/../pnix-profiles"
VENDOR_DIR=""
VENDOR_LOCK="${SCRIPT_DIR}/vendor-lock.tsv"
FETCH_VENDOR=0
ALLOW_DIRTY=0
GIT_BUNDLE=0

REQUIRED_TOOLS=(gum fzf micro)
ALL_CANDIDATE_ARCHES=(x86_64 aarch64)
BUILT_ARCHES=()
CORES_EPOCH=0
PROFILES_EPOCH=0
TMP_WORK=""

cleanup() {
  if [ -n "${TMP_WORK:-}" ] && [ -d "$TMP_WORK" ]; then
    rm -rf "$TMP_WORK"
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

usage() {
  cat << 'EOF'
Usage: build-release.sh --cores-tag TAG [OPTIONS]

Build reproducible release tarballs (.tar.gz) and .sha256 checksum files for
pnix-cores (with pinned vendor binaries) and optionally pnix-profiles.

Options:
  --cores-tag TAG        Required SemVer tag in cores repo (e.g. v0.1.0).
  --profiles-tag TAG     Optional SemVer tag in profiles repo (e.g. v0.1.0).
  --arch ARCH            x86_64 | aarch64 | all (default: current uname -m).
  --out DIR              Output directory (default: ./dist).
  --cores-repo PATH      Path to pnix-cores git repository (default: ../pnix-cores).
  --profiles-repo PATH   Path to pnix-profiles git repository (default: ../pnix-profiles).
  --vendor-dir DIR       Directory holding vendor/<tool>/<arch>/<tool> (default: <cores-repo>/vendor).
  --vendor-lock FILE     Vendor lock TSV file (default: ./vendor-lock.tsv).
  --fetch-vendor         Download and verify vendor binaries from URLs in vendor-lock.tsv.
  --git-bundle           Also build git-source bundle (pnix-git-<ver>-<arch>.tar.gz) keeping .git.
  --allow-dirty          Allow packaging when the git working tree has uncommitted changes.
  -h, --help             Show this help message.
EOF
}

validate_tag_format() {
  local tag="$1"
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log_err "Invalid tag format '${tag}': expected v<major>.<minor>.<patch> (e.g. v0.1.0)"
    return 1
  fi
}

check_repo_and_tag() {
  local repo="$1" tag="$2" label="$3"
  if [ ! -d "$repo" ] || ! git -C "$repo" rev-parse --git-dir > /dev/null 2>&1; then
    log_err "${label} repository not found: ${repo}"
    return 1
  fi
  if [ "$ALLOW_DIRTY" -eq 0 ]; then
    local status_out
    status_out="$(git -C "$repo" status --porcelain)"
    if [ -n "$status_out" ]; then
      log_err "${label} working tree is dirty (${repo}); commit/stash changes or pass --allow-dirty"
      return 1
    fi
  fi
  if ! git -C "$repo" rev-parse -q --verify "refs/tags/${tag}" > /dev/null 2>&1; then
    log_err "Tag '${tag}' does not exist in ${label} repository (${repo})"
    return 1
  fi
}

# Print "version<TAB>archive_sha256<TAB>binary_sha256<TAB>member<TAB>url" for (tool, arch).
lookup_vendor_lock() {
  local tool="$1" arch="$2"
  [ -f "$VENDOR_LOCK" ] || return 1
  awk -F'\t' -v t="$tool" -v a="$arch" '
    /^[[:space:]]*(#|$)/ { next }
    $1 == t && $2 == a {
      printf "%s\t%s\t%s\t%s\t%s\n", $3, $4, $5, $6, $7
      found = 1
      exit
    }
    END { if (!found) exit 1 }
  ' "$VENDOR_LOCK"
}

sha256_file() {
  sha256sum -- "$1" | awk '{print $1}'
}

write_reproducible_tar() {
  local stage_dir="$1" prefix="$2" epoch="$3" out_tar="$4" tar_sha
  mkdir -p "$(dirname "$out_tar")"
  LC_ALL=C tar \
    --sort=name \
    --mtime="@${epoch}" \
    --owner=0 \
    --group=0 \
    --numeric-owner \
    -cf - -C "$stage_dir" "$prefix" | gzip -n > "$out_tar"
  tar_sha="$(sha256_file "$out_tar")"
  printf '%s  %s\n' "$tar_sha" "$(basename "$out_tar")" > "${out_tar}.sha256"
  log_info "Created ${out_tar}"
  log_info "Created ${out_tar}.sha256 (${tar_sha})"
}

# Verify whether all REQUIRED_TOOLS can be satisfied for a candidate arch in --arch all mode.
arch_is_ready() {
  local target_arch="$1" tool
  for tool in "${REQUIRED_TOOLS[@]}"; do
    if ! lookup_vendor_lock "$tool" "$target_arch" > /dev/null 2>&1; then
      return 1
    fi
    if [ "$FETCH_VENDOR" -eq 0 ] && [ ! -f "${VENDOR_DIR}/${tool}/${target_arch}/${tool}" ]; then
      return 1
    fi
  done
  return 0
}

# Populate vendor/<tool>/<arch>/<tool> into dest_root and print MANIFEST lines to manifest_out.
stage_vendor_for_arch() {
  local target_arch="$1" dest_root="$2" manifest_out="$3"
  local tool row ver archive_sha bin_sha member url src_bin actual_sha dl_dir dl_archive extract_dir
  local -a missing=()

  for tool in "${REQUIRED_TOOLS[@]}"; do
    if ! row="$(lookup_vendor_lock "$tool" "$target_arch")"; then
      missing+=("${tool} (missing from vendor-lock.tsv)")
      continue
    fi
    if [ "$FETCH_VENDOR" -eq 0 ] && [ ! -f "${VENDOR_DIR}/${tool}/${target_arch}/${tool}" ]; then
      missing+=("$tool")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    log_err "Missing vendor binary for ${target_arch}: ${missing[*]} (pass --fetch-vendor to download pinned upstream binaries)"
    return 1
  fi

  : > "$manifest_out"
  for tool in "${REQUIRED_TOOLS[@]}"; do
    row="$(lookup_vendor_lock "$tool" "$target_arch")"
    IFS=$'\t' read -r ver archive_sha bin_sha member url <<< "$row"

    if [ "$FETCH_VENDOR" -eq 1 ]; then
      dl_dir="${TMP_WORK}/dl-${target_arch}-${tool}"
      extract_dir="${dl_dir}/extract"
      dl_archive="${dl_dir}/archive.tar.gz"
      mkdir -p "$extract_dir"
      log_info "Fetching ${tool} ${ver} (${target_arch}) from ${url}"
      if ! curl -fsSL "$url" -o "$dl_archive"; then
        log_err "Failed to download ${tool} from ${url}"
        return 1
      fi
      actual_sha="$(sha256_file "$dl_archive")"
      if [ "$actual_sha" != "$archive_sha" ]; then
        log_err "Archive SHA-256 mismatch for ${tool} (${target_arch}): expected ${archive_sha}, got ${actual_sha}"
        return 1
      fi
      if ! tar -xzf "$dl_archive" -C "$extract_dir" "$member"; then
        log_err "Failed to extract '${member}' from ${tool} archive"
        return 1
      fi
      src_bin="${extract_dir}/${member}"
    else
      src_bin="${VENDOR_DIR}/${tool}/${target_arch}/${tool}"
    fi

    if [ ! -f "$src_bin" ]; then
      log_err "Vendor binary file not found: ${src_bin}"
      return 1
    fi
    actual_sha="$(sha256_file "$src_bin")"
    if [ "$actual_sha" != "$bin_sha" ]; then
      log_err "Binary SHA-256 mismatch for ${tool} (${target_arch}): expected ${bin_sha}, got ${actual_sha}"
      return 1
    fi

    mkdir -p "${dest_root}/vendor/${tool}/${target_arch}"
    cp -- "$src_bin" "${dest_root}/vendor/${tool}/${target_arch}/${tool}"
    chmod 0755 "${dest_root}/vendor/${tool}/${target_arch}/${tool}"
    printf '%s=%s sha256=%s\n' "$tool" "$ver" "$actual_sha" >> "$manifest_out"
  done

  stage_vendor_fonts "$dest_root" "$manifest_out"
}

# Stage arch-independent vendored fonts (arch=noarch in vendor-lock.tsv) when
# pinned in vendor-lock.tsv and present locally (or fetched with --fetch-vendor).
stage_vendor_fonts() {
  local dest_root="$1" manifest_out="$2"
  local tool arch ver archive_sha file_sha member url base src_file actual_sha dl_dir dl_file
  [ -f "$VENDOR_LOCK" ] || return 0
  while IFS=$'\t' read -r tool arch ver archive_sha file_sha member url; do
    case "$tool" in
      '' | '#'*) continue ;;
    esac
    [ "$arch" = "noarch" ] || continue
    base="$(basename "$member")"
    if [ "$FETCH_VENDOR" -eq 1 ]; then
      dl_dir="${TMP_WORK}/dl-noarch-${tool}"
      mkdir -p "$dl_dir"
      dl_file="${dl_dir}/download"
      log_info "Fetching font ${tool} ${ver} from ${url}"
      if ! curl -fsSL "$url" -o "$dl_file"; then
        log_err "Failed to download font ${tool} from ${url}"
        return 1
      fi
      actual_sha="$(sha256_file "$dl_file")"
      if [ "$actual_sha" != "$archive_sha" ]; then
        log_err "Archive SHA-256 mismatch for ${tool}: expected ${archive_sha}, got ${actual_sha}"
        return 1
      fi
      case "$url" in
        *.zip)
          if command -v unzip > /dev/null 2>&1; then
            unzip -o -q -j "$dl_file" "$member" -d "$dl_dir"
          else
            python3 -c 'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); open(sys.argv[3],"wb").write(z.read(sys.argv[2]))' \
              "$dl_file" "$member" "${dl_dir}/${base}"
          fi
          src_file="${dl_dir}/${base}"
          ;;
        *)
          src_file="$dl_file"
          ;;
      esac
    else
      src_file="${VENDOR_DIR}/fonts/${base}"
      [ -f "$src_file" ] || continue
    fi
    actual_sha="$(sha256_file "$src_file")"
    if [ "$actual_sha" != "$file_sha" ]; then
      log_err "Font SHA-256 mismatch for ${tool}: expected ${file_sha}, got ${actual_sha}"
      return 1
    fi
    mkdir -p "${dest_root}/vendor/fonts"
    cp -- "$src_file" "${dest_root}/vendor/fonts/${base}"
    chmod 0644 "${dest_root}/vendor/fonts/${base}"
    printf 'font_%s=%s sha256=%s\n' "$tool" "$ver" "$actual_sha" >> "$manifest_out"
  done < "$VENDOR_LOCK"
}

# Build or stage libexec/pnix-core for target_arch and record its sha256 in manifest_out.
stage_core_binary() {
  local target_arch="$1" dest_root="$2" manifest_out="$3" ver="$4"
  local go_arch="" out_bin="${dest_root}/libexec/pnix-core" actual_sha=""

  case "$target_arch" in
    x86_64) go_arch="amd64" ;;
    aarch64) go_arch="arm64" ;;
    *)
      log_err "Unsupported architecture for pnix-core: ${target_arch}"
      return 1
      ;;
  esac

  if [ -f "${dest_root}/core/go.mod" ]; then
    mkdir -p "${dest_root}/libexec"
    if command -v go > /dev/null 2>&1; then
      log_info "Building libexec/pnix-core (${target_arch} / ${go_arch})..."
      (
        cd "${dest_root}/core"
        GOOS=linux GOARCH="$go_arch" CGO_ENABLED=0 \
          go build -trimpath -ldflags="-s -w" -o "$out_bin" ./cmd/pnix-core
      )
    elif [ "$target_arch" = "$(uname -m)" ] && [ -x "${CORES_REPO}/libexec/pnix-core" ]; then
      cp -- "${CORES_REPO}/libexec/pnix-core" "$out_bin"
    else
      log_err "Cannot build libexec/pnix-core for ${target_arch}: 'go' not found in PATH and no prebuilt binary available"
      return 1
    fi
  elif [ -f "${CORES_REPO}/libexec/pnix-core" ]; then
    mkdir -p "${dest_root}/libexec"
    cp -- "${CORES_REPO}/libexec/pnix-core" "$out_bin"
  else
    return 0
  fi

  chmod 0755 "$out_bin"
  actual_sha="$(sha256_file "$out_bin")"
  printf 'pnix_core=%s sha256=%s\n' "$ver" "$actual_sha" >> "$manifest_out"
}

build_cores_for_arch() {
  local target_arch="$1"
  local ver="${CORES_TAG#v}"
  local prefix="pnix-cores-${ver}"
  local stage_dir="${TMP_WORK}/stage-cores-${target_arch}"
  local vendor_lines="${TMP_WORK}/vendor-lines-${target_arch}"
  local commit_sha commit_epoch commit_date out_tar

  commit_sha="$(git -C "$CORES_REPO" rev-parse "${CORES_TAG}^{commit}")"
  commit_epoch="$(git -C "$CORES_REPO" show -s --format=%ct "$commit_sha")"
  CORES_EPOCH="$commit_epoch"
  commit_date="$(TZ=UTC git -C "$CORES_REPO" show -s --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ "$commit_sha")"

  rm -rf "$stage_dir"
  mkdir -p "$stage_dir"
  git -C "$CORES_REPO" archive --format=tar --prefix="${prefix}/" "$CORES_TAG" \
    | tar -xf - -C "$stage_dir"

  # Strip non-runtime directories from the release archive.
  rm -rf "${stage_dir}/${prefix}/tests" "${stage_dir}/${prefix}/.github"

  stage_vendor_for_arch "$target_arch" "${stage_dir}/${prefix}" "$vendor_lines"
  stage_core_binary "$target_arch" "${stage_dir}/${prefix}" "$vendor_lines" "$ver"

  {
    printf 'format=1\n'
    printf 'name=pnix-cores\n'
    printf 'version=%s\n' "$ver"
    printf 'tag=%s\n' "$CORES_TAG"
    printf 'commit=%s\n' "$commit_sha"
    printf 'commit_date=%s\n' "$commit_date"
    printf 'arch=%s\n' "$target_arch"
    cat "$vendor_lines"
  } > "${stage_dir}/${prefix}/MANIFEST"
  chmod 0644 "${stage_dir}/${prefix}/MANIFEST"

  out_tar="${OUT_DIR}/pnix-cores-${ver}-${target_arch}.tar.gz"
  write_reproducible_tar "$stage_dir" "$prefix" "$commit_epoch" "$out_tar"
  BUILT_ARCHES+=("$target_arch")
}

build_profiles() {
  local ver="${PROFILES_TAG#v}"
  local prefix="pnix-profiles-${ver}"
  local stage_dir="${TMP_WORK}/stage-profiles"
  local commit_sha commit_epoch commit_date out_tar

  commit_sha="$(git -C "$PROFILES_REPO" rev-parse "${PROFILES_TAG}^{commit}")"
  commit_epoch="$(git -C "$PROFILES_REPO" show -s --format=%ct "$commit_sha")"
  PROFILES_EPOCH="$commit_epoch"
  commit_date="$(TZ=UTC git -C "$PROFILES_REPO" show -s --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ "$commit_sha")"

  rm -rf "$stage_dir"
  mkdir -p "$stage_dir"
  git -C "$PROFILES_REPO" archive --format=tar --prefix="${prefix}/" "$PROFILES_TAG" \
    | tar -xf - -C "$stage_dir"
  rm -rf "${stage_dir}/${prefix}/.github" "${stage_dir}/${prefix}/local"

  {
    printf 'format=1\n'
    printf 'name=pnix-profiles\n'
    printf 'version=%s\n' "$ver"
    printf 'tag=%s\n' "$PROFILES_TAG"
    printf 'commit=%s\n' "$commit_sha"
    printf 'commit_date=%s\n' "$commit_date"
    printf 'upstream=%s\n' "${PNIX_PROFILES_UPSTREAM_URL:-https://github.com/Dringaling/pnix-profiles.git}"
  } > "${stage_dir}/${prefix}/MANIFEST"
  chmod 0644 "${stage_dir}/${prefix}/MANIFEST"

  out_tar="${OUT_DIR}/pnix-profiles-${ver}.tar.gz"
  write_reproducible_tar "$stage_dir" "$prefix" "$commit_epoch" "$out_tar"
}

write_bundle_wrappers() {
  local bundle_root="$1"
  cat > "${bundle_root}/install.sh" << 'EOF'
#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0
set -Eeuo pipefail
DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${DIR}/cores/install.sh" "$@"
EOF
  chmod 0755 "${bundle_root}/install.sh"

  cat > "${bundle_root}/uninstall.sh" << 'EOF'
#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0
set -Eeuo pipefail
DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${DIR}/cores/uninstall.sh" "$@"
EOF
  chmod 0755 "${bundle_root}/uninstall.sh"
}

resolve_git_remote_url() {
  local repo="$1" override="$2" fallback="$3" current=""
  if [ -n "$override" ]; then
    printf '%s\n' "$override"
    return 0
  fi
  current="$(git -C "$repo" remote get-url origin 2> /dev/null || true)"
  if [ -n "$current" ]; then
    printf '%s\n' "$current"
  else
    printf '%s\n' "$fallback"
  fi
}

clone_git_checkout() {
  local src_repo="$1" tag="$2" dest_dir="$3" origin_url="$4"
  git clone --quiet --no-hardlinks "$src_repo" "$dest_dir"
  git -C "$dest_dir" checkout --quiet -B main "${tag}^{commit}"
  git -C "$dest_dir" remote set-url origin "$origin_url"
}

# Build an all-in-one tarball containing cores/, sibling pnix-profiles/, and
# top-level install.sh / uninstall.sh wrappers for easy manual offline installs.
build_bundle_for_arch() {
  local target_arch="$1"
  local cores_ver="${CORES_TAG#v}"
  local profiles_ver="${PROFILES_TAG#v}"
  local prefix="pnix-${cores_ver}"
  local stage_dir="${TMP_WORK}/stage-bundle-${target_arch}"
  local bundle_root="${stage_dir}/${prefix}"
  local bundle_epoch="$CORES_EPOCH" out_tar

  if [ "$PROFILES_EPOCH" -gt "$bundle_epoch" ]; then
    bundle_epoch="$PROFILES_EPOCH"
  fi

  rm -rf "$stage_dir"
  mkdir -p "$bundle_root"
  cp -a "${TMP_WORK}/stage-cores-${target_arch}/pnix-cores-${cores_ver}" "${bundle_root}/cores"
  cp -a "${TMP_WORK}/stage-profiles/pnix-profiles-${profiles_ver}" "${bundle_root}/pnix-profiles"
  write_bundle_wrappers "$bundle_root"

  out_tar="${OUT_DIR}/pnix-${cores_ver}-${target_arch}.tar.gz"
  write_reproducible_tar "$stage_dir" "$prefix" "$bundle_epoch" "$out_tar"
}

# Build a git-source bundle preserving .git history for cores and pnix-profiles
# alongside SHA-256 verified vendor binaries.
build_git_bundle_for_arch() {
  local target_arch="$1"
  local cores_ver="${CORES_TAG#v}"
  local prefix="pnix-git-${cores_ver}"
  local stage_dir="${TMP_WORK}/stage-git-bundle-${target_arch}"
  local bundle_root="${stage_dir}/${prefix}"
  local vendor_lines="${TMP_WORK}/git-vendor-lines-${target_arch}"
  local bundle_epoch="$CORES_EPOCH" out_tar
  local cores_origin profiles_origin

  if [ "$PROFILES_EPOCH" -gt "$bundle_epoch" ]; then
    bundle_epoch="$PROFILES_EPOCH"
  fi

  rm -rf "$stage_dir"
  mkdir -p "$bundle_root"

  cores_origin="$(resolve_git_remote_url "$CORES_REPO" "${PNIX_CORES_UPSTREAM_URL:-}" "https://github.com/Dringaling/pnix.git")"
  profiles_origin="$(resolve_git_remote_url "$PROFILES_REPO" "${PNIX_PROFILES_UPSTREAM_URL:-}" "https://github.com/Dringaling/pnix-profiles.git")"

  clone_git_checkout "$CORES_REPO" "$CORES_TAG" "${bundle_root}/cores" "$cores_origin"
  clone_git_checkout "$PROFILES_REPO" "$PROFILES_TAG" "${bundle_root}/pnix-profiles" "$profiles_origin"

  stage_vendor_for_arch "$target_arch" "${bundle_root}/cores" "$vendor_lines"
  stage_core_binary "$target_arch" "${bundle_root}/cores" "$vendor_lines" "$cores_ver"
  write_bundle_wrappers "$bundle_root"

  out_tar="${OUT_DIR}/pnix-git-${cores_ver}-${target_arch}.tar.gz"
  write_reproducible_tar "$stage_dir" "$prefix" "$bundle_epoch" "$out_tar"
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
    --arch)
      [ "$#" -ge 2 ] || {
        log_err "--arch requires a value"
        exit 2
      }
      ARCH="$2"
      shift 2
      ;;
    --out)
      [ "$#" -ge 2 ] || {
        log_err "--out requires a value"
        exit 2
      }
      OUT_DIR="$2"
      shift 2
      ;;
    --cores-repo)
      [ "$#" -ge 2 ] || {
        log_err "--cores-repo requires a value"
        exit 2
      }
      CORES_REPO="$2"
      shift 2
      ;;
    --profiles-repo)
      [ "$#" -ge 2 ] || {
        log_err "--profiles-repo requires a value"
        exit 2
      }
      PROFILES_REPO="$2"
      shift 2
      ;;
    --vendor-dir)
      [ "$#" -ge 2 ] || {
        log_err "--vendor-dir requires a value"
        exit 2
      }
      VENDOR_DIR="$2"
      shift 2
      ;;
    --vendor-lock)
      [ "$#" -ge 2 ] || {
        log_err "--vendor-lock requires a value"
        exit 2
      }
      VENDOR_LOCK="$2"
      shift 2
      ;;
    --fetch-vendor)
      FETCH_VENDOR=1
      shift
      ;;
    --git-bundle)
      GIT_BUNDLE=1
      shift
      ;;
    --allow-dirty)
      ALLOW_DIRTY=1
      shift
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

if [ -z "$CORES_TAG" ]; then
  log_err "--cores-tag is required"
  usage >&2
  exit 2
fi

if [ "$GIT_BUNDLE" -eq 1 ] && [ -z "$PROFILES_TAG" ]; then
  log_err "--git-bundle requires --profiles-tag"
  usage >&2
  exit 2
fi

case "$ARCH" in
  x86_64 | aarch64 | all) ;;
  *)
    log_err "Unsupported architecture '${ARCH}': expected x86_64, aarch64, or all"
    exit 2
    ;;
esac

if [ ! -f "$VENDOR_LOCK" ]; then
  log_err "Vendor lock file not found: ${VENDOR_LOCK}"
  exit 1
fi

validate_tag_format "$CORES_TAG"
check_repo_and_tag "$CORES_REPO" "$CORES_TAG" "pnix-cores"

if [ -n "$PROFILES_TAG" ]; then
  validate_tag_format "$PROFILES_TAG"
  check_repo_and_tag "$PROFILES_REPO" "$PROFILES_TAG" "pnix-profiles"
fi

if [ -z "$VENDOR_DIR" ]; then
  VENDOR_DIR="${CORES_REPO}/vendor"
fi

TMP_WORK="$(mktemp -d)"

if [ "$ARCH" = "all" ]; then
  built=0
  for cand in "${ALL_CANDIDATE_ARCHES[@]}"; do
    if arch_is_ready "$cand"; then
      build_cores_for_arch "$cand"
      built=$((built + 1))
    else
      log_warn "Skipping architecture '${cand}': missing vendor lock entry or binary"
    fi
  done
  if [ "$built" -eq 0 ]; then
    log_err "No architectures could be packaged for --arch all"
    exit 1
  fi
else
  build_cores_for_arch "$ARCH"
fi

if [ -n "$PROFILES_TAG" ]; then
  build_profiles
  for built_arch in "${BUILT_ARCHES[@]}"; do
    build_bundle_for_arch "$built_arch"
    if [ "$GIT_BUNDLE" -eq 1 ]; then
      build_git_bundle_for_arch "$built_arch"
    fi
  done
fi
