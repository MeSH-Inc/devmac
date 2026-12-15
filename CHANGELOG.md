# Changelog

All notable changes to `devmac` are documented here.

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
