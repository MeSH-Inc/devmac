# Changelog

All notable changes to `devmac` are documented here.

## [0.4.0] - 2026-12-14

### Added
- **Three-layer optional architecture (59 total rules)** keeping high sophistication legible across CLI, `list --all`, and `wizard`:
  - **Layer 1 · Host Role & Compute:** `--role <laptop|workstation|headless>` (`--always-on` aliases `workstation`), hardware-gated `--high-power` (`pmset -c powermode 2`), and headless resilience rules (`autorestart`, `womp`, OS auto-reboot guard, FileVault `fdesetup authrestart` audit, and `authorized_keys`-guarded `/etc/ssh/sshd_config.d/100-devmac.conf`), while keeping `--disable-boot-spotlight` strictly explicit and CLI-only.
  - **Layer 2 · Toolchains & Shared APFS Offload:** Decoupled `--ext-volume` into a shared APFS offload tier (`ext.volume-prep`) with mount-aware shell auto-fallback and unified `devmac ext <status|pause|resume>`; added `--xcode`, `--caches`, `--containers`, `--local-ai` (with OS-headroom-guarded `iogpu.wired_limit_mb` LaunchDaemon + `--gpu-wired-gb`), and `--jvm-mobile` alongside `--rust`.
  - **Layer 3 · Craft, Ergonomics & System Tuning:** Added `--agent-budget` (cross-toolchain thread caps, `Worktrees.noindex`, process/browser audit), `--net-dev` (`kern.ipc.somaxconn=4096`, widened ephemeral ports, bottom-included `~/.config/devmac/ssh_mux.conf` multiplexing with `IgnoreUnknown UseKeychain` and `ControlPath ~/.ssh/cm-%C`, `.local` mDNS audit), `--git-pro` (`histogram`, `zdiff3`, `rerere`, reversible `git maintenance`), expanded `--desktop-qol` (`desktop.typing`, `desktop.save-local`, `desktop.snappy-ui`), `--quiet-cli`, and `--storage-gc` (weekly safe cache-only pruning LaunchAgent for `uv` and `pnpm store`).
- **Declarative host manifest (`~/.config/devmac/profile.json` + `--config <path>`):** `wizard` and live `apply` save this Mac's declared posture so bare `devmac status` and `devmac audit` track drift across macOS updates and manifests can be shared in dotfiles.
- **Transparent composable presets (`--preset <laptop|agent-workstation|ci-mini|ai-studio>`):** Expand cleanly into explicit `profile + role + modules` in `--dry-run`, `list --all`, and `profile.json`.
- **New operational subcommands:**
  - `devmac status` — one-screen posture, drift, external APFS offload health, boot APFS headroom, and receipt dashboard.
  - `devmac ext <status|pause|resume>` — incremental travel pause/resume across Cargo, Xcode `DerivedData`, `sccache` LaunchAgent, and `go env` with volume UUID verification and checkpointed recovery.
  - `devmac disk-audit` — read-only breakdown of APFS local snapshots, boot free-space headroom (`<15%` warning), and developer storage footprint.
  - `devmac gc [--dry-run|--apply]` — safe cache-only pruner defaulting to `--dry-run`.
- **Auto-detect-first 4-step `devmac wizard`:** Probes battery/desktop form factor, High Power capability, mounted APFS SSDs, and installed toolchains upfront.
- **Receipt schema v2:** Extended `DevMacEngine.revert` to restore `-int`/`-float`/sudo `defaults`, multi-key `pmset`, root-owned drop-ins (`/etc/ssh/sshd_config.d/100-devmac.conf`), live `sysctl` restoration on LaunchDaemon removal, `go env`, and `git maintenance` registrations.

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
