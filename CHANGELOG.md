# Changelog

All notable changes to `devmac` are documented here.

## [0.5.0] - 2026-12-14

### Changed
- Demoted `headless.ssh-hardening` and `git.maintenance` to read-only audits (no automatic `/etc/ssh` edits or background remote Git fetches).
- `devmac audit` now shows actionable items by default; pass `-v`/`--verbose` to list passing rules.
- Added concrete next-step hints on `devmac status` and `devmac audit`, and `diff -u` commands on `devmac revert` file conflicts.
- Streamlined `devmac --help` (`devmac help --advanced` shows advanced flags) and narrowed `devmac rust` to read-only status (`pause`/`resume` live exclusively under `devmac ext`).
- Clarified external SSD travel behavior, non-pageable GPU wired-memory risk, and one-way `spctl` Developer Tools TCC registration in wizard prompts and dry-run output; wizard now defaults to `N` for external SSD on battery Macs and no longer auto-selects `ai-studio`.

### Removed
- Removed `--disable-boot-spotlight` (`spotlight.global-disable`) and `--force-cargo-merge` (conflicting Cargo configs always emit `~/.config/devmac/cargo-recommended.toml` without mutating user tables).

### Fixed
- Preserved inherited manifest volume UUIDs when external-volume rules are skipped, reused per-binding UUID verification in multi-volume `rust status`, handled stacked `--dry-run` checks for LaunchDaemons and privileged files, and restored exact prior `latest-receipt.json` bytes on pending-receipt cancellation.

## [0.4.0] - 2026-12-14

### Added
- Host roles and compute flags: `--role <laptop|workstation|headless>`, `--high-power`, and headless resilience rules (power restart/WoL, OS auto-reboot guard, FileVault audit, key-guarded SSH drop-in).
- Shared external APFS offload (`--ext-volume`, `devmac ext <status|pause|resume>`) with volume UUID verification and mount-aware shell fallback.
- Optional toolchain and tuning modules: `--xcode`, `--caches`, `--containers`, `--local-ai` (`--gpu-wired-gb`), `--jvm-mobile`, `--agent-budget`, `--net-dev`, `--git-pro`, `--quiet-cli`, `--storage-gc`, and additional `--desktop-qol` rules.
- Declarative host manifest (`~/.config/devmac/profile.json`, `--config`) and presets (`--preset <laptop|agent-workstation|ci-mini|ai-studio>`).
- Subcommands: `devmac status`, `devmac ext`, `devmac disk-audit`, and `devmac gc` (defaults to `--dry-run`).
- Receipt schema v2 with rollback support for `defaults`, multi-key `pmset`, privileged drop-ins, live `sysctl`/`maxfiles`, `go env`, and `git maintenance`.

### Changed
- Reworked `devmac wizard` to auto-detect hardware, mounted APFS volumes, and installed toolchains.
- Shell `ulimit` rule now emits a soft-only non-lowering `ulimit -Sn 65536` guard.

### Fixed
- Hardened TOML conflict detection, backup/SHA-256 verification, symlink and external-volume rollback safety, SSH `Match`-block checks, and checkpointed partial-revert recovery.

## [0.3.0] - 2026-12-14

### Changed
- **Renamed project, CLI, Swift package, config directory, and LaunchDaemon/LaunchAgent labels from `yolomac` to `devmac`** (`~/.config/devmac/`, `dev.devmac.*`, `MeSH-Inc/devmac`, `brew install MeSH-Inc/tap/devmac`).

## [0.2.0] - 2026-12-14

### Changed
- **Refactored profiles into 2 safe base profiles + 4 orthogonal opt-in modules** (`standard`, `agentic`, `--rust`, `--always-on`, `--desktop-qol`, `--disable-boot-spotlight`).
- Added `devmac list --all` and tightened `security.tcc-preflight` guidance.

### Removed
- Removed deprecated quarantine workarounds (`HOMEBREW_CASK_OPTS="--no-quarantine"`, `LSQuarantine=false`), documenting them under Deprecated Myths Explicitly Avoided.

## [0.1.0] - 2026-12-14

### Added
- Initial zero-dependency Swift CLI (`macOS 14+`, Apple Silicon & Intel universal binary support) with `wizard`, `audit`, `apply`, `revert`, `receipts`, `list`, `volumes`, `rust`, `ack`, `open-panes`, `unquarantine`, `awake`, and `completions`.
