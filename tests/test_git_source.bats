#!/usr/bin/env bats
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0

setup() {
	INSTALLER_ROOT="$(cd -P "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
	BUILD_BIN="${INSTALLER_ROOT}/build-release.sh"
	INSTALLER_BIN="${INSTALLER_ROOT}/pnix-install.sh"
	REAL_CORES="${INSTALLER_ROOT}/../pnix-cores"
	REAL_PROFILES="${INSTALLER_ROOT}/../pnix-profiles"

	export HOME="${BATS_TEST_TMPDIR}/home"
	mkdir -p "$HOME"
	export PNIX_TTY_PATH="${BATS_TEST_TMPDIR}/nonexistent-tty"

	CORES_SRC="${BATS_TEST_TMPDIR}/cores-src"
	PROFILES_SRC="${BATS_TEST_TMPDIR}/profiles-src"
	BARE_CORES="${BATS_TEST_TMPDIR}/bare-cores.git"
	BARE_PROFILES="${BATS_TEST_TMPDIR}/bare-profiles.git"
	VENDOR="${BATS_TEST_TMPDIR}/vendor"
	UPSTREAM="${BATS_TEST_TMPDIR}/upstream"
	DIST="${BATS_TEST_TMPDIR}/dist"
	LOCK="${BATS_TEST_TMPDIR}/vendor-lock.tsv"
	INSTALL_LOG="${BATS_TEST_TMPDIR}/install-calls.log"
	export INSTALL_LOG

	mkdir -p \
		"${CORES_SRC}/bin" \
		"${CORES_SRC}/utils" \
		"${CORES_SRC}/tests" \
		"${CORES_SRC}/.github/workflows" \
		"${CORES_SRC}/vendor" \
		"${PROFILES_SRC}/cached_profiles/void/office" \
		"${PROFILES_SRC}/templates" \
		"${PROFILES_SRC}/catalog"

	printf '#!/usr/bin/env bash\necho ok\n' >"${CORES_SRC}/bin/pnix-list.sh"
	printf '# common\n' >"${CORES_SRC}/utils/common.sh"
	printf 'PNIX_LANG=en\n' >"${CORES_SRC}/.pnix.config"
	printf '# test file\n' >"${CORES_SRC}/tests/dummy.bats"
	printf 'name: ci\n' >"${CORES_SRC}/.github/workflows/ci.yml"
	printf '/vendor/*/*/*\n!/vendor/SHA256SUMS\n' >"${CORES_SRC}/.gitignore"

	cat >"${CORES_SRC}/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${PNIX_INSTALL_ROOT:-${HOME}/.local/share/pnix}"
PROFILES="${PNIX_PROFILES_ROOT:-${SCRIPT_DIR}/../pnix-profiles}"
MODE="copy"
for arg in "$@"; do
  case "$arg" in
    --link) MODE="link" ;;
    --copy) MODE="copy" ;;
  esac
done
printf 'ARGS=%s\nMODE=%s\nROOT=%s\nPROFILES=%s\n' "$*" "$MODE" "$ROOT" "$PROFILES" >>"$INSTALL_LOG"
mkdir -p "$ROOT"
rm -rf "${ROOT}/cores" "${ROOT}/pnix-profiles"
if [ "$MODE" = "link" ]; then
  ln -s "$SCRIPT_DIR" "${ROOT}/cores"
  ln -s "$PROFILES" "${ROOT}/pnix-profiles"
else
  cp -a "$SCRIPT_DIR" "${ROOT}/cores"
  cp -a "$PROFILES" "${ROOT}/pnix-profiles"
fi
EOF
	chmod +x "${CORES_SRC}/bin/pnix-list.sh" "${CORES_SRC}/install.sh"

	git init -q --object-format=sha256 -b main "$CORES_SRC"
	git -C "$CORES_SRC" config user.name Test
	git -C "$CORES_SRC" config user.email test@example.com
	git -C "$CORES_SRC" add -A
	GIT_AUTHOR_DATE="2026-12-01T10:00:00Z" GIT_COMMITTER_DATE="2026-12-01T10:00:00Z" \
		git -C "$CORES_SRC" commit -q -m "init cores"
	git -C "$CORES_SRC" tag v0.1.0

	printf 'NAME="office"\n' >"${PROFILES_SRC}/cached_profiles/void/office/office.conf"
	printf '# template\n' >"${PROFILES_SRC}/templates/void.conf"
	printf '# catalog\n' >"${PROFILES_SRC}/catalog/void-catalog.tsv"
	printf 'field=DESC\n' >"${PROFILES_SRC}/pnix.fzf.conf"

	git init -q --object-format=sha256 -b main "$PROFILES_SRC"
	git -C "$PROFILES_SRC" config user.name Test
	git -C "$PROFILES_SRC" config user.email test@example.com
	git -C "$PROFILES_SRC" add -A
	GIT_AUTHOR_DATE="2026-12-01T10:00:00Z" GIT_COMMITTER_DATE="2026-12-01T10:00:00Z" \
		git -C "$PROFILES_SRC" commit -q -m "init profiles"
	git -C "$PROFILES_SRC" tag v0.1.0

	git clone -q --bare "$CORES_SRC" "$BARE_CORES"
	git clone -q --bare "$PROFILES_SRC" "$BARE_PROFILES"

	mkdir -p "$UPSTREAM"
	: >"$LOCK"
	local tool bin_path bin_sha stage_up arc_path arc_sha member
	for tool in gum fzf micro; do
		mkdir -p "${VENDOR}/${tool}/x86_64"
		bin_path="${VENDOR}/${tool}/x86_64/${tool}"
		printf '#!/bin/sh\necho "%s mock 1.0.0"\n' "$tool" >"$bin_path"
		chmod +x "$bin_path"
		bin_sha="$(sha256sum "$bin_path" | awk '{print $1}')"

		stage_up="${BATS_TEST_TMPDIR}/up-${tool}/pkg"
		mkdir -p "$stage_up"
		cp "$bin_path" "${stage_up}/${tool}"
		member="pkg/${tool}"
		arc_path="${UPSTREAM}/${tool}-x86_64.tar.gz"
		tar -czf "$arc_path" -C "${BATS_TEST_TMPDIR}/up-${tool}" "$member"
		arc_sha="$(sha256sum "$arc_path" | awk '{print $1}')"

		printf '%s\tx86_64\t1.0.0\t%s\t%s\t%s\tfile://%s\n' \
			"$tool" "$arc_sha" "$bin_sha" "$member" "$arc_path" >>"$LOCK"
	done
}

@test "git-bundle: build-release.sh --git-bundle produces verified archive with .git and vendor binaries" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES_SRC" \
		--cores-tag v0.1.0 \
		--profiles-repo "$PROFILES_SRC" \
		--profiles-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--git-bundle \
		--out "$DIST"
	[ "$status" -eq 0 ]

	local git_tar="${DIST}/pnix-git-0.1.0-x86_64.tar.gz"
	local rel_tar="${DIST}/pnix-0.1.0-x86_64.tar.gz"
	[ -f "$git_tar" ]
	[ -f "${git_tar}.sha256" ]
	[ -f "$rel_tar" ]

	(cd "$DIST" && sha256sum -c "$(basename "${git_tar}.sha256")")

	local unpack="${BATS_TEST_TMPDIR}/unpack-git"
	mkdir -p "$unpack"
	tar -xzf "$git_tar" -C "$unpack"

	local root="${unpack}/pnix-git-0.1.0"
	[ -d "${root}/cores/.git" ]
	[ -d "${root}/pnix-profiles/.git" ]
	[ -x "${root}/install.sh" ]
	[ -x "${root}/uninstall.sh" ]
	[ -x "${root}/cores/vendor/gum/x86_64/gum" ]
	[ -x "${root}/cores/vendor/fzf/x86_64/fzf" ]
	[ -x "${root}/cores/vendor/micro/x86_64/micro" ]

	[ "$(git -C "${root}/cores" symbolic-ref --short HEAD)" = "main" ]
	[ -z "$(git -C "${root}/cores" status --porcelain)" ]
	[ -z "$(git -C "${root}/pnix-profiles" status --porcelain)" ]

	# Standard release tarball must remain free of .git metadata.
	! tar -tzf "$rel_tar" | grep -qE '/\.git(/|$)'
}

@test "git-bundle: --git-bundle requires --profiles-tag" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES_SRC" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--git-bundle \
		--out "$DIST"
	[ "$status" -eq 2 ]
	[[ "$output" == *"--profiles-tag"* ]]
}

@test "from-source: verifies vendor checksums from vendor-lock.tsv and rejects mismatch cleanly" {
	local src_dir="${BATS_TEST_TMPDIR}/src-verify"

	# Corrupt cached gum binary.
	local bad_vendor="${BATS_TEST_TMPDIR}/bad-vendor"
	cp -a "$VENDOR" "$bad_vendor"
	printf 'corrupted\n' >"${bad_vendor}/gum/x86_64/gum"

	PNIX_CORES_REPO_URL="file://${BARE_CORES}" \
		PNIX_PROFILES_REPO_URL="file://${BARE_PROFILES}" \
		run bash "$INSTALLER_BIN" \
		--from-source \
		--source-dir "$src_dir" \
		--arch x86_64 \
		--vendor-dir "$bad_vendor" \
		--vendor-lock "$LOCK" \
		--offline \
		--fetch-vendor-only \
		--no-prompt
	[ "$status" -ne 0 ]
	[[ "$output" == *"SHA-256 mismatch"* ]]
	[ ! -e "${src_dir}/pnix-cores/vendor/gum/x86_64/gum" ]
	[ ! -e "${src_dir}/pnix-cores/vendor/fzf/x86_64/fzf" ]

	# Now run with valid vendor cache.
	PNIX_CORES_REPO_URL="file://${BARE_CORES}" \
		PNIX_PROFILES_REPO_URL="file://${BARE_PROFILES}" \
		run bash "$INSTALLER_BIN" \
		--from-source \
		--source-dir "$src_dir" \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--offline \
		--fetch-vendor-only \
		--no-prompt
	[ "$status" -eq 0 ]
	[ -x "${src_dir}/pnix-cores/vendor/gum/x86_64/gum" ]
	[ -x "${src_dir}/pnix-cores/vendor/fzf/x86_64/fzf" ]
	[ -x "${src_dir}/pnix-cores/vendor/micro/x86_64/micro" ]
}

@test "from-source: clones bare repos, installs with --link by default, and supports --copy/--local-dir/--lang" {
	local src_dir="${BATS_TEST_TMPDIR}/src-link"
	local local_dir="${BATS_TEST_TMPDIR}/my-local"
	mkdir -p "$local_dir"

	PNIX_CORES_REPO_URL="file://${BARE_CORES}" \
		PNIX_PROFILES_REPO_URL="file://${BARE_PROFILES}" \
		run bash "$INSTALLER_BIN" \
		--from-source \
		--source-dir "$src_dir" \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--offline \
		--local-dir "$local_dir" \
		--lang vi \
		--no-prompt
	[ "$status" -eq 0 ]

	[ -L "${HOME}/.local/share/pnix/cores" ]
	[ -L "${HOME}/.local/share/pnix/pnix-profiles" ]
	[ "$(readlink -f "${HOME}/.local/share/pnix/cores")" = "$(readlink -f "${src_dir}/pnix-cores")" ]
	[ "$(readlink -f "${HOME}/.local/share/pnix/pnix-profiles")" = "$(readlink -f "${src_dir}/pnix-profiles")" ]
	[ -d "${src_dir}/pnix-cores/.git" ]
	[ -d "${src_dir}/pnix-profiles/.git" ]
	grep -q "MODE=link" "$INSTALL_LOG"
	grep -q -- "--local-dir ${local_dir}" "$INSTALL_LOG"
	grep -q -- "--lang vi" "$INSTALL_LOG"
	grep -q -- "--no-prompt" "$INSTALL_LOG"

	# Verify --copy mode installs real directories instead of symlinks.
	local copy_root="${BATS_TEST_TMPDIR}/copy-root"
	PNIX_INSTALL_ROOT="$copy_root" \
		PNIX_CORES_REPO_URL="file://${BARE_CORES}" \
		PNIX_PROFILES_REPO_URL="file://${BARE_PROFILES}" \
		run bash "$INSTALLER_BIN" \
		--from-source \
		--source-dir "$src_dir" \
		--copy \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--offline \
		--no-prompt
	[ "$status" -eq 0 ]
	[ -d "${copy_root}/cores" ]
	[ ! -L "${copy_root}/cores" ]
	[ -d "${copy_root}/pnix-profiles" ]
	[ ! -L "${copy_root}/pnix-profiles" ]
}

@test "from-source: refuses dirty existing checkout without modifying it" {
	local src_dir="${BATS_TEST_TMPDIR}/src-dirty"
	mkdir -p "$src_dir"
	git clone -q "file://${BARE_CORES}" "${src_dir}/pnix-cores"
	git clone -q "file://${BARE_PROFILES}" "${src_dir}/pnix-profiles"

	printf '# user edit\n' >>"${src_dir}/pnix-cores/utils/common.sh"

	run bash "$INSTALLER_BIN" \
		--from-source \
		--source-dir "$src_dir" \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--offline \
		--no-prompt
	[ "$status" -ne 0 ]
	[[ "$output" == *"dirty"* ]]
	grep -q '# user edit' "${src_dir}/pnix-cores/utils/common.sh"
}

@test "from-source: real pnix-update --check detects git mode on linked source install" {
	[ -d "$REAL_CORES" ] || skip "pnix-cores sibling repo not present"
	[ -d "$REAL_PROFILES" ] || skip "pnix-profiles sibling repo not present"

	local bare_real_cores="${BATS_TEST_TMPDIR}/bare-real-cores.git"
	local bare_real_profiles="${BATS_TEST_TMPDIR}/bare-real-profiles.git"
	git clone -q --bare "$REAL_CORES" "$bare_real_cores"
	git clone -q --bare "$REAL_PROFILES" "$bare_real_profiles"

	local src_dir="${BATS_TEST_TMPDIR}/real-src"
	mkdir -p "$src_dir"
	git clone -q "$bare_real_cores" "${src_dir}/pnix-cores"
	git clone -q "$bare_real_profiles" "${src_dir}/pnix-profiles"

	mkdir -p "${HOME}/.local/share/pnix" "${HOME}/.config/pnix"
	ln -s "${src_dir}/pnix-cores" "${HOME}/.local/share/pnix/cores"
	ln -s "${src_dir}/pnix-profiles" "${HOME}/.local/share/pnix/pnix-profiles"

	PNIX_INSTALL_ROOT="${HOME}/.local/share/pnix" \
		PNIX_PROFILES_ROOT="${HOME}/.local/share/pnix/pnix-profiles" \
		PNIX_NO_PROMPT=1 \
		run bash "${HOME}/.local/share/pnix/cores/bin/pnix-update.sh" --check
	[ "$status" -eq 0 ]
	[[ "$output" != *"release"* ]]
	[[ "$output" != *"MANIFEST"* ]]
}

@test "from-source: piped stdin install fetches PNIX_VENDOR_LOCK_URL when local lockfile is absent" {
	local empty_cwd="${BATS_TEST_TMPDIR}/empty-cwd"
	local src_dir="${BATS_TEST_TMPDIR}/src-piped"
	mkdir -p "$empty_cwd"

	run bash -c "
		cd '${empty_cwd}'
		PNIX_CORES_REPO_URL='file://${BARE_CORES}' \
		PNIX_PROFILES_REPO_URL='file://${BARE_PROFILES}' \
		PNIX_VENDOR_LOCK_URL='file://${LOCK}' \
		bash -s -- --from-source --source-dir '${src_dir}' --arch x86_64 --vendor-dir '${VENDOR}' --fetch-vendor-only --no-prompt < '${INSTALLER_BIN}'
	"
	[ "$status" -eq 0 ]
	[ -x "${src_dir}/pnix-cores/vendor/gum/x86_64/gum" ]
	[ -x "${src_dir}/pnix-cores/vendor/fzf/x86_64/fzf" ]
	[ -x "${src_dir}/pnix-cores/vendor/micro/x86_64/micro" ]
}
