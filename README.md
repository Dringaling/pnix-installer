<!-- SPDX-FileCopyrightText: 2026 Dringaling -->
<!-- SPDX-License-Identifier: MPL-2.0 -->

# pnix-installer

Release packaging and one-command installer for [pnix](https://github.com/Dringaling/pnix).

## Quick install (user-space, no sudo)

```sh
curl -fsSL https://raw.githubusercontent.com/Dringaling/pnix-installer/main/pnix-install.sh | bash
```

By default, `pnix-install.sh`:

1. Queries the latest release of `Dringaling/pnix`.
2. Downloads both `pnix-cores-<version>-<arch>.tar.gz` and `pnix-profiles-<version>.tar.gz` plus their `.sha256` checksums.
3. Verifies SHA-256 digests and archive path prefixes before unpacking.
4. Installs `pnix` under `${XDG_DATA_HOME:-~/.local/share}/pnix/{cores,pnix-profiles}` and creates command symlinks in `~/.local/bin` via `cores/install.sh`.
5. Prompts for display language (`en` / `vi`) and default editor (saved to `~/.config/pnix/config`) on `/dev/tty` during a fresh install.

### Installer options

```sh
# Pin a specific version or pre-set language/editor without prompting:
curl -fsSL https://raw.githubusercontent.com/Dringaling/pnix-installer/main/pnix-install.sh \
  | bash -s -- --version v0.1.0 --lang vi --editor @bundled

# Non-interactive install (with optional custom local profiles directory):
curl -fsSL https://raw.githubusercontent.com/Dringaling/pnix-installer/main/pnix-install.sh \
  | bash -s -- --no-prompt --local-dir ~/my-pnix-local
```

### Install from source (`--from-source`)

Clone `pnix-installer` and prepare `pnix-cores` + `pnix-profiles` with SHA-256 verified vendor binaries in one command:

```sh
git clone https://github.com/Dringaling/pnix-installer.git
cd pnix-installer

# Clone pnix-cores & pnix-profiles, verify vendor binaries against vendor-lock.tsv,
# and symlink (~/.local/share/pnix/{cores,pnix-profiles}) for git-mode pnix-update:
./pnix-install.sh --from-source          # or: make install-source
```

Useful source-install flags:

- `--link` *(default with `--from-source`)* / `--copy`: symlink or copy checkouts into `~/.local/share/pnix/`.
- `--source-dir <DIR>`: directory containing or receiving `pnix-cores` and `pnix-profiles` (default: `~/.local/share/pnix-src`).
- `--vendor-dir <DIR>` / `--offline`: reuse a local vendor cache without downloading.
- `--with-fonts`: also download and verify optional bundled terminal fonts (`vendor/fonts/`).
- `--fetch-vendor-only` (or `make fetch-vendor`): populate and verify `cores/vendor/` without running `install.sh`.

### Upgrading & uninstalling

- **Upgrade:** run `pnix-update` (which checks GitHub Releases and verifies `.sha256` automatically on tarball installations) or re-run `pnix-install.sh`. Because user profiles (`~/.config/pnix/local/`), active settings (`~/.config/pnix/config`), and state (`~/.local/state/pnix/`) live outside `~/.local/share/pnix/`, upgrades replace `cores/` and `pnix-profiles/` cleanly without touching user data; `cores.prev/` keeps the previous release for rollback.
- **Uninstall:**
  ```sh
  ~/.local/share/pnix/cores/uninstall.sh              # advisory uninstall; keeps fonts, ~/.config/pnix, and ~/.local/state/pnix by default
  ~/.local/share/pnix/cores/uninstall.sh --remove-fonts --purge-data
  ```

### Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `PNIX_RELEASE_REPO` | `Dringaling/pnix` | GitHub `owner/repo` hosting releases |
| `PNIX_RELEASE_BASE_URL` | `https://github.com/<repo>/releases/download` | Mirror or local `file://` release base URL |
| `PNIX_RELEASE_API_URL` | `https://api.github.com/repos/<repo>/releases/latest` | Endpoint returning latest release JSON |
| `PNIX_INSTALL_ROOT` | `${XDG_DATA_HOME:-~/.local/share}/pnix` | Target directory holding `cores/` and `pnix-profiles/` |
| `PNIX_NO_PROMPT` | `0` | Set `1` to disable all interactive prompts |

---

## Release packaging (`build-release.sh`)

Maintainers cut a release by tagging `Dringaling/pnix-profiles` **first**, then tagging `Dringaling/pnix` with the same `v<major>.<minor>.<patch>` tag:

```sh
git -C pnix-profiles tag -a v0.1.0 -m "pnix-profiles v0.1.0"
git -C pnix-profiles push origin v0.1.0

git -C pnix-cores tag -a v0.1.0 -m "pnix v0.1.0"
git -C pnix-cores push origin v0.1.0
```

Pushing a `v*` tag to `Dringaling/pnix` triggers `.github/workflows/release-reusable.yml`, which fetches and verifies pinned vendor binaries (`vendor-lock.tsv`), builds reproducible tarballs + `.sha256` files (`pnix-cores-<ver>-<arch>.tar.gz`, `pnix-profiles-<ver>.tar.gz`, and the all-in-one manual bundle `pnix-<ver>-<arch>.tar.gz`), merges `CHANGELOG.md` via `build-release-notes.sh`, and creates a **Draft Release** on `Dringaling/pnix` for manual review before publishing.

To build release artifacts locally:

```sh
./build-release.sh \
  --cores-repo ../pnix-cores \
  --cores-tag v0.1.0 \
  --profiles-repo ../pnix-profiles \
  --profiles-tag v0.1.0 \
  --arch x86_64 \
  --out ./dist
```

Pass `--git-bundle` to also produce `pnix-git-<ver>-<arch>.tar.gz` (preserving `.git` checkouts alongside verified vendor binaries for `--link` / git-mode `pnix-update`).

## Development & tests

```sh
make test   # bats tests/
make lint   # shfmt -d + shellcheck -x
```
