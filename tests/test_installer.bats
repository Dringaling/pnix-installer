#!/usr/bin/env bats
# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0

setup() {
	INSTALLER_ROOT="$(cd -P "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
	INSTALLER_BIN="${INSTALLER_ROOT}/pnix-install.sh"
	export HOME="${BATS_TEST_TMPDIR}/home"
	mkdir -p "$HOME"

	RELEASE_DIR="${BATS_TEST_TMPDIR}/releases"
	MOCK_BIN="${BATS_TEST_TMPDIR}/mocks"
	INSTALL_LOG="${BATS_TEST_TMPDIR}/install-calls.log"
	STDIN_LOG="${BATS_TEST_TMPDIR}/install-stdin.log"
	export INSTALL_LOG STDIN_LOG

	mkdir -p "$RELEASE_DIR" "$MOCK_BIN"
	write_mock_curl
	export PATH="${MOCK_BIN}:${PATH}"

	build_fixture_release "0.1.0" "x86_64"
	build_fixture_release "0.2.0" "x86_64"

	cat >"${RELEASE_DIR}/latest.json" <<'EOF'
{
  "name": "pnix v0.2.0",
  "tag_name": "v0.2.0",
  "draft": false
}
EOF

	export PNIX_RELEASE_BASE_URL="file://${RELEASE_DIR}"
	export PNIX_RELEASE_API_URL="file://${RELEASE_DIR}/latest.json"
	export PNIX_TTY_PATH="${BATS_TEST_TMPDIR}/nonexistent-tty"
}

write_mock_curl() {
	REAL_CURL="$(command -v curl)"
	export REAL_CURL
	cat >"${MOCK_BIN}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${CURL_FAIL:-0}" = "1" ]; then
  echo "curl: simulated network error" >&2
  exit 22
fi
exec "$REAL_CURL" "$@"
EOF
	chmod +x "${MOCK_BIN}/curl"
}

build_fixture_release() {
	local ver="$1" arch="$2"
	local out="${RELEASE_DIR}/v${ver}"
	local work="${BATS_TEST_TMPDIR}/work-${ver}-${arch}"
	local cdir="${work}/pnix-cores-${ver}"
	local pdir="${work}/pnix-profiles-${ver}"
	mkdir -p "${cdir}/bin" "${cdir}/vendor/gum/${arch}" "${pdir}/templates" "${pdir}/cached_profiles/void/office" "$out"

	printf 'version=%s\n' "$ver" >"${cdir}/MANIFEST"
	printf '#!/usr/bin/env bash\necho "pnix %s"\n' "$ver" >"${cdir}/bin/pnix-list.sh"
	printf 'PNIX_LANG=en\n' >"${cdir}/.pnix.config"
	printf 'gum-%s\n' "$ver" >"${cdir}/vendor/gum/${arch}/gum"
	chmod +x "${cdir}/bin/pnix-list.sh" "${cdir}/vendor/gum/${arch}/gum"

	cat >"${cdir}/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ARGS=%s\n' "$*" >> "$INSTALL_LOG"
if [ "${MOCK_READ_TTY:-0}" = "1" ]; then
  read -r line || line="<eof>"
  printf 'STDIN=%s\n' "$line" >> "$STDIN_LOG"
fi
if [ "${MOCK_INSTALL_FAIL:-0}" = "1" ]; then
  echo "mock install.sh failure" >&2
  exit 1
fi
EOF
	chmod +x "${cdir}/install.sh"

	printf 'version=%s\n' "$ver" >"${pdir}/MANIFEST"
	printf 'fzf_ver=%s\n' "$ver" >"${pdir}/pnix.fzf.conf"
	printf '# template %s\n' "$ver" >"${pdir}/templates/void.conf"
	printf 'NAME="office"\nVERSION="%s"\n' "$ver" >"${pdir}/cached_profiles/void/office/office.conf"

	local ctar="${out}/pnix-cores-${ver}-${arch}.tar.gz"
	local ptar="${out}/pnix-profiles-${ver}.tar.gz"
	tar -czf "$ctar" -C "$work" "pnix-cores-${ver}"
	tar -czf "$ptar" -C "$work" "pnix-profiles-${ver}"
	printf '%s  %s\n' "$(sha256sum "$ctar" | awk '{print $1}')" "$(basename "$ctar")" >"${ctar}.sha256"
	printf '%s  %s\n' "$(sha256sum "$ptar" | awk '{print $1}')" "$(basename "$ptar")" >"${ptar}.sha256"
}

@test "installer: default user-space install unpacks cores and pnix-profiles" {
	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -eq 0 ]
	[ -x "${HOME}/.local/share/pnix/cores/bin/pnix-list.sh" ]
	[ -f "${HOME}/.local/share/pnix/pnix-profiles/templates/void.conf" ]
	[ -f "${HOME}/.local/share/pnix/pnix-profiles/pnix.fzf.conf" ]
	grep -qx "version=0.1.0" "${HOME}/.local/share/pnix/cores/MANIFEST"
}

@test "installer: forwards --no-rc, --lang, and --editor to cores/install.sh" {
	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64 --no-rc --lang vi --editor @bundled
	[ "$status" -eq 0 ]
	grep -q -- "--no-rc" "$INSTALL_LOG"
	grep -q -- "--lang vi" "$INSTALL_LOG"
	grep -q -- "--editor @bundled" "$INSTALL_LOG"
}

@test "installer: --system and --prefix are rejected cleanly" {
	PNIX_FAKE_UID=1000 run bash "$INSTALLER_BIN" --system --version v0.1.0 --arch x86_64
	[ "$status" -eq 2 ]
	[[ "$output" == *"--system"* ]]
	[ ! -d "${HOME}/.local/share/pnix" ]
	[ ! -f "$INSTALL_LOG" ]
}

@test "installer: refuses to run as root unless PNIX_ALLOW_ROOT=1" {
	PNIX_FAKE_UID=0 run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -ne 0 ]
	[[ "$output" == *"root"* ]]
	[ ! -d "${HOME}/.local/share/pnix" ]
}

@test "installer: --version accepts bare SemVer without leading v" {
	run bash "$INSTALLER_BIN" --version 0.1.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "version=0.1.0" "${HOME}/.local/share/pnix/cores/MANIFEST"
}

@test "installer: resolves latest release from GitHub API JSON when --version is omitted" {
	run bash "$INSTALLER_BIN" --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "version=0.2.0" "${HOME}/.local/share/pnix/cores/MANIFEST"
}

@test "installer: aborts before writing when cores .sha256 mismatches" {
	printf '0000000000000000000000000000000000000000000000000000000000000000  pnix-cores-0.1.0-x86_64.tar.gz\n' \
		>"${RELEASE_DIR}/v0.1.0/pnix-cores-0.1.0-x86_64.tar.gz.sha256"
	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -ne 0 ]
	[[ "$output" == *"checksum mismatch"* ]]
	[ ! -d "${HOME}/.local/share/pnix/cores" ]
}

@test "installer: aborts before writing when profiles .sha256 mismatches" {
	printf '0000000000000000000000000000000000000000000000000000000000000000  pnix-profiles-0.1.0.tar.gz\n' \
		>"${RELEASE_DIR}/v0.1.0/pnix-profiles-0.1.0.tar.gz.sha256"
	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -ne 0 ]
	[[ "$output" == *"checksum mismatch"* ]]
	[ ! -d "${HOME}/.local/share/pnix/cores" ]
}

@test "installer: aborts when .sha256 file is missing" {
	rm -f "${RELEASE_DIR}/v0.1.0/pnix-cores-0.1.0-x86_64.tar.gz.sha256"
	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -ne 0 ]
	[ ! -d "${HOME}/.local/share/pnix/cores" ]
}

@test "installer: CURL_FAIL leaves an existing installation untouched" {
	bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	CURL_FAIL=1 run bash "$INSTALLER_BIN" --version v0.2.0 --arch x86_64
	[ "$status" -ne 0 ]
	grep -qx "version=0.1.0" "${HOME}/.local/share/pnix/cores/MANIFEST"
}

@test "installer: rejects archive with unexpected prefix before touching installation" {
	local bad_work="${BATS_TEST_TMPDIR}/bad-tar"
	mkdir -p "${bad_work}/wrong-prefix"
	printf 'bad\n' >"${bad_work}/wrong-prefix/file"
	local ctar="${RELEASE_DIR}/v0.1.0/pnix-cores-0.1.0-x86_64.tar.gz"
	tar -czf "$ctar" -C "$bad_work" "wrong-prefix"
	printf '%s  %s\n' "$(sha256sum "$ctar" | awk '{print $1}')" "$(basename "$ctar")" >"${ctar}.sha256"

	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -ne 0 ]
	[[ "$output" == *"Unexpected archive entry"* ]]
	[ ! -d "${HOME}/.local/share/pnix/cores" ]
}

@test "installer: rolls back both cores.prev and pnix-profiles when cores/install.sh fails" {
	bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	mkdir -p "${HOME}/.local/share/pnix/pnix-profiles/local/cached_profiles/void/myprof"
	printf 'NAME="myprof"\n' >"${HOME}/.local/share/pnix/pnix-profiles/local/cached_profiles/void/myprof/myprof.conf"

	MOCK_INSTALL_FAIL=1 run bash "$INSTALLER_BIN" --version v0.2.0 --arch x86_64
	[ "$status" -ne 0 ]
	grep -qx "version=0.1.0" "${HOME}/.local/share/pnix/cores/MANIFEST"
	grep -qx "version=0.1.0" "${HOME}/.local/share/pnix/pnix-profiles/MANIFEST"
	[ -f "${HOME}/.local/share/pnix/pnix-profiles/local/cached_profiles/void/myprof/myprof.conf" ]
}

@test "installer: upgrade swaps cores to 0.2.0 and removes cores.prev" {
	bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	run bash "$INSTALLER_BIN" --version v0.2.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "version=0.2.0" "${HOME}/.local/share/pnix/cores/MANIFEST"
	[ ! -e "${HOME}/.local/share/pnix/cores.prev" ]
}

@test "installer: upgrade leaves XDG local/ untouched and updates root pnix.fzf.conf" {
	bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	local local_dir="${HOME}/.config/pnix/local"
	mkdir -p "${local_dir}/cached_profiles/void/custom" "${local_dir}/profiles/void"
	printf 'NAME="custom"\n' >"${local_dir}/cached_profiles/void/custom/custom.conf"
	ln -s "../../cached_profiles/void/custom" "${local_dir}/profiles/void/custom"

	run bash "$INSTALLER_BIN" --version v0.2.0 --arch x86_64
	[ "$status" -eq 0 ]
	[ -f "${local_dir}/cached_profiles/void/custom/custom.conf" ]
	[ -L "${local_dir}/profiles/void/custom" ]
	grep -qx "fzf_ver=0.2.0" "${HOME}/.local/share/pnix/pnix-profiles/pnix.fzf.conf"
}

@test "installer: upgrade leaves XDG config and state untouched" {
	bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	mkdir -p "${HOME}/.config/pnix" "${HOME}/.local/state/pnix/void"
	printf 'PNIX_LANG=vi\n' >"${HOME}/.config/pnix/config"
	printf 'PNIX_TOKEN=deadbeef00\n' >"${HOME}/.local/state/pnix/void/state"

	run bash "$INSTALLER_BIN" --version v0.2.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "PNIX_LANG=vi" "${HOME}/.config/pnix/config"
	grep -qx "PNIX_TOKEN=deadbeef00" "${HOME}/.local/state/pnix/void/state"
}

@test "installer: upgrade with existing installation automatically passes --no-configure" {
	local fake_tty="${BATS_TEST_TMPDIR}/fake-tty"
	printf '\n' >"$fake_tty"
	export PNIX_TTY_PATH="$fake_tty"

	bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	mkdir -p "${HOME}/.config/pnix"
	printf 'PNIX_LANG=vi\n' >"${HOME}/.config/pnix/config"
	: >"$INSTALL_LOG"

	run bash "$INSTALLER_BIN" --version v0.2.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -q -- "--no-configure" "$INSTALL_LOG"
}

@test "installer: PNIX_NO_PROMPT=1 passes --no-prompt and --no-configure even when TTY exists" {
	local fake_tty="${BATS_TEST_TMPDIR}/fake-tty"
	printf 'vi\n' >"$fake_tty"
	PNIX_TTY_PATH="$fake_tty" PNIX_NO_PROMPT=1 run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -q -- "--no-prompt" "$INSTALL_LOG"
	grep -q -- "--no-configure" "$INSTALL_LOG"
}

@test "installer: missing TTY falls back cleanly to non-interactive user install" {
	PNIX_TTY_PATH="${BATS_TEST_TMPDIR}/does-not-exist" run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -q -- "--no-prompt" "$INSTALL_LOG"
}

@test "installer: piped curl | bash redirects PNIX_TTY_PATH to cores/install.sh on first install" {
	local fake_tty="${BATS_TEST_TMPDIR}/fake-tty"
	printf 'tty-answer-vi\n' >"$fake_tty"
	export PNIX_TTY_PATH="$fake_tty"
	export MOCK_READ_TTY=1

	run bash -c 'cat "$1" | bash -s -- --version v0.1.0 --arch x86_64' _ "$INSTALLER_BIN"
	[ "$status" -eq 0 ]
	grep -qx "STDIN=tty-answer-vi" "$STDIN_LOG"
	! grep -q -- "--no-configure" "$INSTALL_LOG"
}

@test "installer: -h and --help print usage and exit 0" {
	run bash "$INSTALLER_BIN" -h
	[ "$status" -eq 0 ]
	[[ "$output" == *"Usage: pnix-install.sh"* ]]
}

@test "installer: consecutive upgrades clean up cores.prev and roll back cleanly on failure" {
	build_fixture_release "0.1.1" "x86_64"
	build_fixture_release "0.1.2" "x86_64"

	run bash "$INSTALLER_BIN" --version v0.1.0 --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "version=0.1.0" "${HOME}/.local/share/pnix/cores/MANIFEST"

	# Upgrade #1: v0.1.0 -> v0.1.1
	run bash "$INSTALLER_BIN" --version v0.1.1 --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "version=0.1.1" "${HOME}/.local/share/pnix/cores/MANIFEST"
	[ ! -e "${HOME}/.local/share/pnix/cores.prev" ]
	[ ! -e "${HOME}/.local/share/pnix/cores.prev/cores" ]

	# Upgrade #2 (failing): v0.1.1 -> v0.1.2 rolls back cleanly to v0.1.1
	MOCK_INSTALL_FAIL=1 run bash "$INSTALLER_BIN" --version v0.1.2 --arch x86_64
	[ "$status" -ne 0 ]
	grep -qx "version=0.1.1" "${HOME}/.local/share/pnix/cores/MANIFEST"
	[ ! -e "${HOME}/.local/share/pnix/cores.prev" ]
	[ ! -e "${HOME}/.local/share/pnix/cores.prev/cores" ]
	[ ! -e "${HOME}/.local/share/pnix/cores/cores" ]

	# Upgrade #2 (succeeding): v0.1.1 -> v0.1.2
	run bash "$INSTALLER_BIN" --version v0.1.2 --arch x86_64
	[ "$status" -eq 0 ]
	grep -qx "version=0.1.2" "${HOME}/.local/share/pnix/cores/MANIFEST"
	[ ! -e "${HOME}/.local/share/pnix/cores.prev" ]
	[ ! -e "${HOME}/.local/share/pnix/cores.prev/cores" ]
}
