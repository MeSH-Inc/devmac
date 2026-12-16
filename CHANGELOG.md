# Changelog

All notable changes to `devmac` are documented here.

## [0.6.1] - 2026-12-15

### Added
- **`devmac guide` (also `devmac help --agent`) & portable [skills/devmac/SKILL.md](skills/devmac/SKILL.md):** Ships a concise, zero-network 5-phase AI-agent interview & execution playbook directly inside the Homebrew binary so any fresh coding agent can guide a Mac developer through `devmac` cleanly.
- **`devmac discover [--json]`:** Fast (`<1s`), read-only single-shot discovery report exposing hardware, boot APFS headroom, cross-module `memoryBudget`, detected toolchains (`AppDetector.detectToolchainModules`), qualified vs unsuitable external volumes, shell/`ZDOTDIR`/declarative-dotfile hints (Nix, Chezmoi, Stow, `conf.d`), `sudoCached`, existing config flags, saved manifest, and actionable audit items without running slow recursive `disk-audit` scans.
- **Zero-friction `sudo` & System Settings handoff on `devmac apply`:** `ActionOutcome` now includes `automation` (`auto-user`/`auto-sudo`/`guided-gui`/`audit-only`), and `ApplySummary` emits `pendingSudoRuleIDs`, a ready-to-paste `followUpSudoCommand` whenever `--no-sudo` skips privileged rules, and `followUpPanesCommand` for remaining manual System Settings panes (both in `--json` and terminal output).

### Changed
- Streamlined [README.md](README.md) (~85 lines) with a one-line copy-paste AI-agent quickstart alongside `devmac wizard`, and split [AGENTS.md](AGENTS.md) cleanly into a pointer to `devmac guide` / `skills/devmac/SKILL.md` plus contributor maintenance rules.
- Added automated doc-parity tests enforcing byte-for-byte sync between `AgentGuide.markdown` and `skills/devmac/SKILL.md` and verifying every rule in `RuleRegistry.allRules()` appears in `docs/SETTINGS-MATRIX.md`.

## [0.6.0] - 2026-12-15

### Security
- **`security.touchid-sudo` root-ownership hardening & auto-remediation:** `devmac` no longer auto-wires user-owned Homebrew PAM binaries (`/opt/homebrew/lib/pam/pam_reattach.so`) into root `/etc/pam.d/sudo_local` (which would allow any user-space process to escalate to root on the next `sudo`). Only verified root-owned, non-group/world-writable paths (e.g., `/Library/PAM/pam_reattach.so`) are wired. Existing `/etc/pam.d/sudo_local` files are scanned for missing or user-writable absolute PAM paths on `audit`; vulnerable `pam_reattach.so` lines inside devmac's own `<= v0.5.0` contiguous managed stanza are automatically remediated on `devmac apply --only security.touchid-sudo`, and `devmac revert` refuses to re-install a backup that would re-introduce unsafe PAM lines.
- **`devmac unquarantine` broad-path, symlink, archive & Apple trust guards:** Refuses recursive quarantine stripping on broad system, user, and volume roots (case-insensitively on macOS APFS and across `/System/Volumes/Data` firmlinks), refuses accidental `sudo devmac unquarantine`, acts on symlinks without dereferencing outside targets (`xattr -d -r -s`), inspects Apple/Developer-ID trust chains (`codesign --verify --deep --strict -R=...`, `pkgutil --check-signature` for `.pkg`, archive/disk-image containers, and bounded recursive directory scans), distinguishes `xattr` probe errors from absent attributes, and requires explicit confirmation or `--yes` for unsigned, ad-hoc, self-signed/untrusted, invalid, archive/disk-image, or unverified-directory targets.
- **Post-install SHA-256 verification & private staging:** Root-destined temp files use explicit `0600` mode inside `0700` `~/.config/devmac/tmp/`, and `sudo install` targets are read back and SHA-256 verified against staged content.

### Added
- **Advisory process locking (`~/.config/devmac/.devmac.lock`):** Live mutating commands (`apply`, `revert`, `wizard`, `ext pause/resume`, `gc --apply`, `ack`) acquire an atomic kernel `flock(2)` lock (`O_EXLOCK | O_NONBLOCK`) and weekly `devmac-gc.sh` serializes against the same lock via `/usr/bin/lockf` so concurrent coding agents or scheduled GC jobs cannot race on receipts, manifests, or logs.
- **Cross-module host memory budget analyzer (`HostMemoryBudget`):** Sums static/non-pageable reservations across Apple Silicon `iogpu.wired_limit_mb`, Docker Desktop / Colima / Podman VM RAM, and Gradle `-Xmx` (respecting final `--only`/`--skip` rule selection), exposed in `devmac status` (`--json` adds `memoryBudget`), `containers.runtime-audit`, and `local-ai.gpu-wired-limit`.
- **MDM / Managed Preferences detection (`CFPreferencesAppValueIsForced`):** `defaults`-mutating rules, `devmac ext pause/resume`, and `devmac revert` detect MDM-enforced preferences instead of silently recording ineffective overrides.
- **Running-app & active-build warnings:** `xcode.derived-data`, `desktop.finder`, `desktop.snappy-ui`, `limits.app-nap-off`, `local-ai.ollama-tuning`, and `devmac ext pause` warn when target apps or active build processes (`cargo`, `rustc`, `swiftc`, `xcodebuild`, `go`, `sccache`) are running.
- **`ZDOTDIR` support & non-interactive zsh `.zshenv` inspection:** Resolves `ZDOTDIR` from the environment or `~/.zshenv`, detects interactive-only early returns in `.zshrc` preceding the devmac hook, and accurately verifies actual `source`/`.` hooks in `~/.zshenv`.

### Changed
- **`local-ai.gpu-wired-limit` RAM overcommit guard:** Holds automatic `iogpu.wired_limit_mb` raises with a warning when combined GPU + container VM + Gradle allocations exceed safe host headroom (pass `--gpu-wired-gb <N>` explicitly to override).
- **`devmac unquarantine` exit behavior:** Non-TTY invocations on unsigned, ad-hoc, untrusted, archive/disk-image, or unverified-directory targets now exit `2` unless `--yes` is passed; unreadable `xattr` probes exit `1`.
- **Strict `devmac revert` argument validation:** Rejects ambiguous combinations (`--all` with `--receipt`, `--only`/`--skip`, or stray positional arguments) with exit `2`.
- **`devmac gc` / `storage.gc-agent`:** Honors offloaded `UV_CACHE_DIR` / `HOMEBREW_CACHE` from devmac's managed shell env, refreshes active-process checks immediately before each tool (including Ruby-hosted `brew.rb` and Node-hosted `pnpm.cjs`/`pnpm.mjs`), rotates `gc.log` at 1 MiB using raw-byte appends, and relaxes `nounset` around env sourcing under macOS Bash 3.2.
- **`net.ssh-mux`:** Guards against macOS's 104-byte `sun_path` socket limit (`~/.ssh/cm-%C` -> `~/.ssh/%C` -> warning), expands multi-component `Include` directory globs (and `Include=` / quoted spaces) when checking `IgnoreUnknown`, and audits group/world-writable modes on `~/.ssh`, `~/.ssh/config`, and `~/.config/devmac/ssh_mux.conf`.
- **Fish completions:** Added `--only`, `--skip`, `--shell-rc`, and `ack` rule-ID completions for parity with zsh and bash.

### Fixed
- **Rollback & transactional integrity:** Coalesced file writes reject intervening external edits instead of discarding them on revert; privileged PAM/LaunchDaemon/`pmset` and `defaults` mutations persist recovery checkpoints before mutating; `devmac revert` detects manual post-apply changes on `pmset`, live `sysctl`, and `maxfiles` before overwriting; stacked dry-run rollback tracks `/etc/pam.d/sudo_local`.
- **Interactive `apply` & external-volume safety:** Interactive `apply` verifies `profile.json` did not drift while waiting at the confirmation prompt; live `apply` blocks rules overlapping active `devmac ext pause` bindings and re-verifies external volume UUID immediately before mutating dependent rules; `ext pause` marks `sccacheNeedsReload=true` before modifying the plist.
- **Multi-key `defaults` & `XcodeDerivedDataRule`:** Skips already-configured keys (avoiding bogus `prior == appliedValue` revert records) and reports unknown Time Machine probes consistently across dry-run and live execution.
- **Release & test harness hardening:** Sandboxed `CLIIntegrationTests` with `CFFIXED_USER_HOME` and `DEVMAC_REQUIRE_CLI_BINARY=1`; hardened `scripts/release.sh` with strict git state checks, atomic staging, notarization JSON `Accepted` verification, `COPYFILE_DISABLE=1` AppleDouble check, and `depends_on macos: :sonoma`.

### Upgrade Notes (from `<= v0.5.0`)
- Run `devmac apply --only security.touchid-sudo` if you previously enabled Touch ID sudo with Homebrew `pam-reattach` so any user-owned `/opt/homebrew/lib/pam/pam_reattach.so` line is cleanly stripped from `/etc/pam.d/sudo_local`.
- If you enabled `--storage-gc` or `--net-dev`, run `devmac apply --only storage.gc-agent,net.ssh-mux` to pick up `lockf` GC serialization, mount-aware cache env loading, and `sun_path`-safe SSH multiplexing.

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
