# Changelog

All notable changes to `devmac` are documented here.

## [0.3.0] - 2026-12-14

### Changed
- **Renamed project, CLI, Swift package, config directory, and LaunchDaemon/LaunchAgent labels from `yolomac` to `devmac`** (`~/.config/devmac/`, `dev.devmac.*`, `MeSH-Inc/devmac`, `brew install MeSH-Inc/tap/devmac`).

## [0.2.0] - 2026-12-14

### Changed
- **Refactored profiles into 2 safe base profiles + 4 orthogonal opt-in modules** for maximum legibility and zero security weakening in any profile:
  - Base profiles: `standard` (any dev Mac) and `agentic` (daily-driver Macs running coding agents & parallel toolchains).
  - Orthogonal opt-in modules: `--rust`, `--always-on` (`power.ac-awake`), `--desktop-qol` (`desktop.finder` + `desktop.key-repeat`, so accented-character users can `--skip desktop.key-repeat`), and `--disable-boot-spotlight` (`spotlight.global-disable`, headless/CI boxes only).
  - Added `yolomac list --all` to inspect the complete rule matrix (profiles + opt-in modules) in terminal and `--json` formats.
- Tightened `security.tcc-preflight` guidance to clarify that Full Disk Access, Accessibility, and Automation are optional per-workflow reviews.

### Removed
- Removed the `yolo` profile, `security.brew-no-quarantine` (`HOMEBREW_CASK_OPTS="--no-quarantine"`, dropped in Homebrew 5.0+), and `security.ls-quarantine-off` (`com.apple.LaunchServices LSQuarantine=false`, ignored on modern macOS 14–26), documenting both quarantine myths under Deprecated Myths Explicitly Avoided. Use `yolomac unquarantine <path>...` for specific trusted binaries.

## [0.1.0] - 2026-12-14

### Added
- Zero-dependency Swift CLI (`macOS 14+`, Apple Silicon & Intel universal binary support) with interactive `wizard`, `audit`, `apply`, `revert`, `receipts`, `list`, `volumes`, `rust`, `ack`, `open-panes`, `unquarantine`, `awake`, and `completions` subcommands.
- Three tiered profiles (`standard`, `agentic`, `yolo`) covering Spotlight exclusions (`.noindex` + System Settings Privacy), Developer Tools (`Privacy_DevTools`), `DevToolsSecurity`, update-safe Touch ID `sudo` (with `tmux` `pam_reattach.so` detection), Local Network & TCC pre-flight, Time Machine exclusions, iCloud workspace hazard audit, `maxfiles` `65536/524288` LaunchDaemon, CrashReporter suppression, App Nap disabling, Git macOS performance flags, Homebrew agent env, and fresh-Mac Xcode CLT / Rosetta 2 checks.
- Optional External APFS SSD & high-velocity agentic Rust module: APFS enforcement (rejects ExFAT/FAT32), Cargo 1.91+ native `build.build-dir` (`{workspace-path-hash}`) with older-Cargo wrapper fallback, pluggable `sccache`/`kache`/`zccache` compiler cache support, stable private-`TMPDIR` `sccache` LaunchAgent, hardware-sized agentic concurrency caps, Cargo 1.88+ cache GC, SSD-friendly debug profile, non-destructive TOML table conflict guard, and `yolomac rust status|pause|resume`.
- Full `--dry-run`, byte-for-byte backups, multi-run receipt stack (`yolomac receipts`, `yolomac revert`, `yolomac revert --all`), multi-shell support (`zsh`, `bash`, `fish`, plus `--no-shell-rc`), and foreground `posix_spawn` TTY auth for `sudo -v`.
- Release packaging script (`scripts/release.sh`) supporting universal builds, Developer ID signing, Apple notarization, SHA-256 sums, and Homebrew Formula generation.
