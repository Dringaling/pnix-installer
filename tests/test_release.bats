#!/usr/bin/env bats
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0

setup() {
	INSTALLER_ROOT="$(cd -P "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
	BUILD_BIN="${INSTALLER_ROOT}/build-release.sh"
	CORES="${BATS_TEST_TMPDIR}/cores"
	PROFILES="${BATS_TEST_TMPDIR}/profiles"
	VENDOR="${BATS_TEST_TMPDIR}/vendor"
	UPSTREAM="${BATS_TEST_TMPDIR}/upstream"
	DIST="${BATS_TEST_TMPDIR}/dist"
	LOCK="${BATS_TEST_TMPDIR}/vendor-lock.tsv"

	mkdir -p \
		"${CORES}/bin" \
		"${CORES}/utils" \
		"${CORES}/tests" \
		"${CORES}/.github/workflows" \
		"${CORES}/vendor" \
		"${PROFILES}/cached_profiles/void/office" \
		"${PROFILES}/templates" \
		"${PROFILES}/catalog"

	printf '#!/usr/bin/env bash\necho ok\n' >"${CORES}/bin/pnix-list.sh"
	printf '# common\n' >"${CORES}/utils/common.sh"
	printf '#!/usr/bin/env bash\necho install\n' >"${CORES}/install.sh"
	printf 'PNIX_LANG=en\n' >"${CORES}/.pnix.config"
	printf 'plain\tall\tname desc\n' >"${CORES}/views.tsv"
	mkdir -p "${CORES}/libexec"
	printf '#!/bin/sh\necho pnix-core mock\n' >"${CORES}/libexec/pnix-core"
	chmod +x "${CORES}/libexec/pnix-core"
	printf '# test file\n' >"${CORES}/tests/dummy.bats"
	printf 'name: ci\n' >"${CORES}/.github/workflows/ci.yml"
	chmod +x "${CORES}/bin/pnix-list.sh" "${CORES}/install.sh"
	printf '/libexec/\n' >"${CORES}/.gitignore"

	git init -q --object-format=sha256 -b main "$CORES"
	git -C "$CORES" config user.name Test
	git -C "$CORES" config user.email test@example.com
	git -C "$CORES" add -A
	GIT_AUTHOR_DATE="2026-12-01T10:00:00Z" GIT_COMMITTER_DATE="2026-12-01T10:00:00Z" \
		git -C "$CORES" commit -q -m "init cores"
	git -C "$CORES" tag v0.1.0

	printf 'NAME="office"\n' >"${PROFILES}/cached_profiles/void/office/office.conf"
	printf '# template\n' >"${PROFILES}/templates/void.conf"
	printf '# catalog\n' >"${PROFILES}/catalog/void-catalog.tsv"
	printf 'field=DESC\n' >"${PROFILES}/pnix.fzf.conf"

	git init -q --object-format=sha256 -b main "$PROFILES"
	git -C "$PROFILES" config user.name Test
	git -C "$PROFILES" config user.email test@example.com
	git -C "$PROFILES" add -A
	GIT_AUTHOR_DATE="2026-12-01T10:00:00Z" GIT_COMMITTER_DATE="2026-12-01T10:00:00Z" \
		git -C "$PROFILES" commit -q -m "init profiles"
	git -C "$PROFILES" tag v0.1.0

	# Build fake vendor binaries + upstream archives + lockfile.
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

@test "release: packages valid tag with runtime files and MANIFEST" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local tar_file="${DIST}/pnix-cores-0.1.0-x86_64.tar.gz"
	[ -f "$tar_file" ]
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/MANIFEST"
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/bin/pnix-list.sh"
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/utils/common.sh"
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/install.sh"
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/.pnix.config"
}

@test "release: excludes .git, tests/, and .github/ from archive" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local list
	list="$(tar -tzf "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz")"
	! grep -qE '/\.git(/|$)|/tests(/|$)|/\.github(/|$)' <<<"$list"
}

@test "release: bundles executable vendor binaries from --vendor-dir" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local unpack="${BATS_TEST_TMPDIR}/unpack"
	mkdir -p "$unpack"
	tar -xzf "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" -C "$unpack"
	for tool in gum fzf micro; do
		[ -x "${unpack}/pnix-cores-0.1.0/vendor/${tool}/x86_64/${tool}" ]
		cmp -s "${VENDOR}/${tool}/x86_64/${tool}" \
			"${unpack}/pnix-cores-0.1.0/vendor/${tool}/x86_64/${tool}"
	done
}

@test "release: every archive entry starts with pnix-cores-0.1.0/" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local bad
	bad="$(tar -tzf "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" | grep -v '^pnix-cores-0\.1\.0/' || true)"
	[ -z "$bad" ]
}

@test "release: MANIFEST records 64-char SHA-256 commit and metadata" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local expected_sha unpack="${BATS_TEST_TMPDIR}/unpack-m"
	expected_sha="$(git -C "$CORES" rev-parse HEAD)"
	[ "${#expected_sha}" -eq 64 ]
	mkdir -p "$unpack"
	tar -xzf "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" -C "$unpack"
	local mf="${unpack}/pnix-cores-0.1.0/MANIFEST"
	grep -qx "format=1" "$mf"
	grep -qx "name=pnix-cores" "$mf"
	grep -qx "version=0.1.0" "$mf"
	grep -qx "tag=v0.1.0" "$mf"
	grep -qx "commit=${expected_sha}" "$mf"
	grep -qx "commit_date=2026-12-01T10:00:00Z" "$mf"
	grep -qx "arch=x86_64" "$mf"
}

@test "release: MANIFEST records exact binary sha256 for gum, fzf, micro" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local unpack="${BATS_TEST_TMPDIR}/unpack-v"
	mkdir -p "$unpack"
	tar -xzf "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" -C "$unpack"
	local mf="${unpack}/pnix-cores-0.1.0/MANIFEST"
	for tool in gum fzf micro; do
		local sha
		sha="$(sha256sum "${VENDOR}/${tool}/x86_64/${tool}" | awk '{print $1}')"
		grep -qx "${tool}=1.0.0 sha256=${sha}" "$mf"
	done
}

@test "release: .sha256 checksum file validates with sha256sum -c" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	run bash -c 'cd "$1" && sha256sum -c pnix-cores-0.1.0-x86_64.tar.gz.sha256' _ "$DIST"
	[ "$status" -eq 0 ]
}

@test "release: two runs on the same tag produce bit-identical tarballs" {
	local d1="${BATS_TEST_TMPDIR}/d1"
	local d2="${BATS_TEST_TMPDIR}/d2"
	bash "$BUILD_BIN" --cores-repo "$CORES" --cores-tag v0.1.0 --arch x86_64 \
		--vendor-dir "$VENDOR" --vendor-lock "$LOCK" --out "$d1"
	sleep 1
	bash "$BUILD_BIN" --cores-repo "$CORES" --cores-tag v0.1.0 --arch x86_64 \
		--vendor-dir "$VENDOR" --vendor-lock "$LOCK" --out "$d2"
	cmp -s "${d1}/pnix-cores-0.1.0-x86_64.tar.gz" "${d2}/pnix-cores-0.1.0-x86_64.tar.gz"
	cmp -s "${d1}/pnix-cores-0.1.0-x86_64.tar.gz.sha256" "${d2}/pnix-cores-0.1.0-x86_64.tar.gz.sha256"
}

@test "release: --fetch-vendor downloads and verifies both archive and binary sha256" {
	rm -rf "$VENDOR"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--fetch-vendor \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	[ -f "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" ]
}

@test "release: --fetch-vendor fails when upstream archive sha256 mismatches" {
	printf 'corrupt\n' >>"${UPSTREAM}/gum-x86_64.tar.gz"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--fetch-vendor \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -ne 0 ]
	[[ "$output" == *"Archive SHA-256 mismatch"* ]]
	[ ! -f "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" ]
}

@test "release: fails when local vendor binary does not match vendor-lock.tsv" {
	printf '# tampered\n' >>"${VENDOR}/gum/x86_64/gum"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -ne 0 ]
	[[ "$output" == *"Binary SHA-256 mismatch"* ]]
}

@test "release: shipped vendor-lock.tsv matches pnix-cores/vendor/SHA256SUMS" {
	local real_lock="${INSTALLER_ROOT}/vendor-lock.tsv"
	local real_sums="${INSTALLER_ROOT}/../pnix-cores/vendor/SHA256SUMS"
	[ -f "$real_lock" ]
	[ -f "$real_sums" ]
	for tool in gum fzf micro; do
		local lock_sha sums_sha
		lock_sha="$(awk -F'\t' -v t="$tool" '$1 == t && $2 == "x86_64" {print $5}' "$real_lock")"
		sums_sha="$(awk -v p="vendor/${tool}/x86_64/${tool}" '$2 == p {print $1}' "$real_sums")"
		[ -n "$lock_sha" ]
		[ "$lock_sha" = "$sums_sha" ]
	done
}

@test "release: rejects dirty working tree by default" {
	printf '# dirty\n' >>"${CORES}/utils/common.sh"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -ne 0 ]
	[[ "$output" == *"dirty"* ]]
	[ ! -e "$DIST" ]
}

@test "release: --allow-dirty packages the tagged commit despite dirty tree" {
	printf '# dirty\n' >>"${CORES}/utils/common.sh"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--allow-dirty \
		--out "$DIST"
	[ "$status" -eq 0 ]
	[ -f "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" ]
}

@test "release: fails clearly when tag does not exist" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v9.9.9 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -ne 0 ]
	[[ "$output" == *"v9.9.9"* ]]
}

@test "release: rejects invalid non-SemVer tag format" {
	git -C "$CORES" tag release-1
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag release-1 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -ne 0 ]
	[[ "$output" == *"Invalid tag format"* ]]
}

@test "release: fails and lists missing tool when vendor binary is absent" {
	rm -f "${VENDOR}/fzf/x86_64/fzf"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -ne 0 ]
	[[ "$output" == *"fzf"* ]]
}

@test "release: --arch all packages available x86_64 and warns about unconfigured aarch64" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch all \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	[ -f "${DIST}/pnix-cores-0.1.0-x86_64.tar.gz" ]
	[[ "$output" == *"Skipping architecture 'aarch64'"* ]]
}

@test "release: --profiles-tag builds pnix-profiles tarball including root pnix.fzf.conf" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--profiles-repo "$PROFILES" \
		--profiles-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local ptar="${DIST}/pnix-profiles-0.1.0.tar.gz"
	[ -f "$ptar" ]
	[ -f "${ptar}.sha256" ]
	run bash -c 'cd "$1" && sha256sum -c pnix-profiles-0.1.0.tar.gz.sha256' _ "$DIST"
	[ "$status" -eq 0 ]
	tar -tzf "$ptar" | grep -qx "pnix-profiles-0.1.0/MANIFEST"
	tar -tzf "$ptar" | grep -qx "pnix-profiles-0.1.0/pnix.fzf.conf"
	tar -tzf "$ptar" | grep -qx "pnix-profiles-0.1.0/cached_profiles/void/office/office.conf"
	local punpack="${BATS_TEST_TMPDIR}/unpack-profiles"
	mkdir -p "$punpack"
	tar -xzf "$ptar" -C "$punpack"
	grep -qx "upstream=https://github.com/Dringaling/pnix-profiles.git" \
		"${punpack}/pnix-profiles-0.1.0/MANIFEST"
}

@test "release-notes: merges cores and profiles CHANGELOG sections when both match" {
	local c_log="${BATS_TEST_TMPDIR}/cores-CHANGELOG.md"
	local p_log="${BATS_TEST_TMPDIR}/profiles-CHANGELOG.md"
	local out="${BATS_TEST_TMPDIR}/RELEASE-NOTES.md"
	cat >"$c_log" <<'EOF'
# Changelog

## [Unreleased]

## [0.1.0] - 2026-12-05

### Added
- Core CLI commands.
EOF
	cat >"$p_log" <<'EOF'
# Changelog

## [0.1.0] - 2026-12-05

### Added
- 28 Void Linux profiles.
EOF
	run bash "${INSTALLER_ROOT}/build-release-notes.sh" \
		--cores-tag v0.1.0 \
		--profiles-tag v0.1.0 \
		--cores-changelog "$c_log" \
		--profiles-changelog "$p_log" \
		--out "$out"
	[ "$status" -eq 0 ]
	grep -q '## Core (`pnix-cores`)' "$out"
	grep -q 'Core CLI commands\.' "$out"
	grep -q '## Profiles (`pnix-profiles`)' "$out"
	grep -q '28 Void Linux profiles\.' "$out"
	grep -q -- '--version v0.1.0' "$out"
}

@test "release-notes: omits Profiles section when profiles changelog has no entry for release" {
	local c_log="${BATS_TEST_TMPDIR}/cores-CHANGELOG.md"
	local p_log="${BATS_TEST_TMPDIR}/profiles-CHANGELOG.md"
	cat >"$c_log" <<'EOF'
## [0.1.1] - 2026-12-06

### Fixed
- Hotfix in installer.
EOF
	cat >"$p_log" <<'EOF'
## [0.1.0] - 2026-12-05

### Added
- Initial profiles.
EOF
	run bash "${INSTALLER_ROOT}/build-release-notes.sh" \
		--cores-tag v0.1.1 \
		--profiles-tag v0.1.1 \
		--cores-changelog "$c_log" \
		--profiles-changelog "$p_log"
	[ "$status" -eq 0 ]
	[[ "$output" == *'Hotfix in installer.'* ]]
	[[ "$output" != *'## Profiles (`pnix-profiles`)'* ]]
	[[ "$output" == *'*(unchanged)*'* ]]
}

@test "release-notes: cores-only hotfix reusing older profiles tag omits Profiles section unless forced" {
	local c_log="${BATS_TEST_TMPDIR}/cores-CHANGELOG.md"
	local p_log="${BATS_TEST_TMPDIR}/profiles-CHANGELOG.md"
	cat >"$c_log" <<'EOF'
## [0.1.1] - 2026-12-06

### Fixed
- Core bugfix only.
EOF
	cat >"$p_log" <<'EOF'
## [0.1.0] - 2026-12-05

### Added
- Initial profiles.
EOF
	run bash "${INSTALLER_ROOT}/build-release-notes.sh" \
		--cores-tag v0.1.1 \
		--profiles-tag v0.1.0 \
		--cores-changelog "$c_log" \
		--profiles-changelog "$p_log"
	[ "$status" -eq 0 ]
	[[ "$output" != *'Initial profiles.'* ]]
	[[ "$output" == *'`v0.1.0` *(unchanged)*'* ]]

	run bash "${INSTALLER_ROOT}/build-release-notes.sh" \
		--cores-tag v0.1.1 \
		--profiles-tag v0.1.0 \
		--cores-changelog "$c_log" \
		--profiles-changelog "$p_log" \
		--include-profiles-notes
	[ "$status" -eq 0 ]
	[[ "$output" == *'## Profiles (`pnix-profiles`)'* ]]
	[[ "$output" == *'Initial profiles.'* ]]
}

@test "release-notes: extracts real v0.1.0 entries from sibling cores and profiles repos" {
	local cores_cl="${INSTALLER_ROOT}/../pnix-cores/CHANGELOG.md"
	local prof_cl="${INSTALLER_ROOT}/../pnix-profiles/CHANGELOG.md"
	[ -f "$cores_cl" ] || skip "sibling pnix-cores/CHANGELOG.md not present"
	[ -f "$prof_cl" ] || skip "sibling pnix-profiles/CHANGELOG.md not present"
	run bash "${INSTALLER_ROOT}/build-release-notes.sh" \
		--cores-tag v0.1.0 \
		--profiles-tag v0.1.0 \
		--cores-changelog "$cores_cl" \
		--profiles-changelog "$prof_cl"
	[ "$status" -eq 0 ]
	[[ "$output" == *'# pnix v0.1.0'* ]]
	[[ "$output" == *'## Core (`pnix-cores`)'* ]]
	[[ "$output" == *'## Profiles (`pnix-profiles`)'* ]]
	[[ "$output" == *'28 curated Void Linux'* ]]
}

@test "release: --profiles-tag also produces reproducible all-in-one pnix-<ver>-<arch>.tar.gz bundle" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--profiles-repo "$PROFILES" \
		--profiles-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local bundle="${DIST}/pnix-0.1.0-x86_64.tar.gz"
	[ -f "$bundle" ]
	[ -f "${bundle}.sha256" ]
	run bash -c 'cd "$1" && sha256sum -c pnix-0.1.0-x86_64.tar.gz.sha256' _ "$DIST"
	[ "$status" -eq 0 ]
	tar -tzf "$bundle" | grep -qx "pnix-0.1.0/install.sh"
	tar -tzf "$bundle" | grep -qx "pnix-0.1.0/uninstall.sh"
	tar -tzf "$bundle" | grep -qx "pnix-0.1.0/cores/MANIFEST"
	tar -tzf "$bundle" | grep -qx "pnix-0.1.0/pnix-profiles/MANIFEST"
	tar -tzf "$bundle" | grep -qx "pnix-0.1.0/pnix-profiles/cached_profiles/void/office/office.conf"

	local dist2="${BATS_TEST_TMPDIR}/dist2"
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--profiles-repo "$PROFILES" \
		--profiles-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$dist2"
	[ "$status" -eq 0 ]
	[ "$(sha256sum "$bundle" | awk '{print $1}')" = "$(sha256sum "${dist2}/pnix-0.1.0-x86_64.tar.gz" | awk '{print $1}')" ]
}

@test "release: packages views.tsv and gitignored libexec/pnix-core into cores tarball" {
	run bash "$BUILD_BIN" \
		--cores-repo "$CORES" \
		--cores-tag v0.1.0 \
		--arch x86_64 \
		--vendor-dir "$VENDOR" \
		--vendor-lock "$LOCK" \
		--out "$DIST"
	[ "$status" -eq 0 ]
	local tar_file="${DIST}/pnix-cores-0.1.0-x86_64.tar.gz"
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/views.tsv"
	tar -tzf "$tar_file" | grep -qx "pnix-cores-0.1.0/libexec/pnix-core"
	local unpack="${BATS_TEST_TMPDIR}/unpack-core"
	mkdir -p "$unpack"
	tar -xzf "$tar_file" -C "$unpack"
	[ -x "${unpack}/pnix-cores-0.1.0/libexec/pnix-core" ]
	grep -q '^pnix_core=0.1.0 sha256=' "${unpack}/pnix-cores-0.1.0/MANIFEST"
}
