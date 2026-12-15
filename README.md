# devmac

macOS CLI that audits, applies, and reverts developer, workstation, and agentic-workflow settings (macOS 14 Sonoma, 15 Sequoia, and 26 Tahoe).

Default macOS settings index build directories with Spotlight (`mds_stores`), scan every newly compiled test binary with `syspolicyd`/XProtect, cap `launchd` soft file descriptors at `256`, cap localhost socket backlogs at `128`, retain deleted `target/` and `DerivedData/` directories in hourly Time Machine local snapshots, throttle backgrounded terminals via App Nap, and silently drop local-network traffic from CLI tools.

`devmac` packages verified fixes into **2 safe base profiles** (`standard`, `agentic`) plus a **3-layer optional architecture** — **Layer 1: Host Role & Compute**, **Layer 2: Toolchains & Shared APFS Offload**, and **Layer 3: Craft, Ergonomics & System Tuning** — along with transparent composable presets (`--preset`), declarative host manifests (`~/.config/devmac/profile.json`), `--dry-run` previews, and byte-for-byte backups for `devmac revert`.

It makes no network requests, collects no telemetry, and never weakens Gatekeeper, disables SIP, edits `TCC.db`, or mutates Spotlight's internal `VolumeConfiguration.plist`. Settings that macOS restricts to GUI consent open the exact System Settings pane instead.

## Install

Pre-built universal (`arm64` + `x86_64`), Developer ID signed, Apple-notarized binary (no Xcode Command Line Tools required):

```bash
brew install MeSH-Inc/tap/devmac
```

Or build from source (macOS 14+, Swift 6+, zero external dependencies):

```bash
git clone https://github.com/MeSH-Inc/devmac.git
cd devmac
make install-local   # installs to ~/.local/bin/devmac
```

## Quickstart

```bash
# Auto-detect-first 4-step interactive setup wizard (saves ~/.config/devmac/profile.json)
devmac wizard

# One-screen posture, drift, external APFS offload & disk headroom dashboard
devmac status

# Read-only audit (bare `devmac audit` auto-loads ~/.config/devmac/profile.json if saved)
devmac audit --profile agentic --rust

# Preview a transparent composable preset + shared external APFS offload
devmac apply --preset agent-workstation --ext-volume /Volumes/DevSSD --rust --xcode --dry-run

# Inspect disk bloat & preview safe cache-only pruning
devmac disk-audit
devmac gc               # defaults to --dry-run; pass `--apply` to execute

# Inspect or revert saved changes
devmac receipts
devmac revert --dry-run
devmac revert           # or: devmac revert --all
```

## For AI agents

See [AGENTS.md](AGENTS.md) for the step-by-step protocol coding agents should follow when auditing a user's Mac, handling `sudo` and existing dotfiles safely, walking through manual System Settings panes, and verifying rollback receipts.

## Subcommands

| Command | Purpose |
|---|---|
| `devmac wizard` | Auto-detect-first 4-step interactive setup wizard (default when run with no args on a TTY) |
| `devmac status` | One-screen dashboard: saved posture, drift summary, external APFS offload health & boot APFS headroom |
| `devmac audit` | Read-only drift & health check (actionable-only by default; `-v`/`--verbose` for all, `--strict`, `--json`) |
| `devmac apply` | Preview and apply rules (`--dry-run`, `--yes`, `--no-sudo`, `--no-shell-rc`, `--only`, `--skip`, saves `profile.json`) |
| `devmac revert` | Undo the latest active receipt (or `--all` / `--receipt <path>`) |
| `devmac receipts` | List saved apply receipts and their active/reverted state |
| `devmac list` | Tabulate rules, 3 optional layers, explicit tradeoffs & preset expansions (`--all` shows the full 58-rule matrix) |
| `devmac volumes` | Inspect mounted external drives for APFS qualification (rejects ExFAT/FAT32 and read-only drives) |
| `devmac ext <status\|pause\|resume>` | Inspect or incrementally pause/resume persistent external APFS offload bindings (Cargo, Xcode, sccache, Go) with UUID verification when unplugging a MacBook |
| `devmac rust [status]` | Inspect Rust Cargo routing and `sccache` telemetry (for pause/resume use `devmac ext <pause\|resume>`) |
| `devmac disk-audit` | Read-only breakdown of APFS local snapshots, boot free-space headroom, build caches, simulators, AVDs, container VMs & AI models |
| `devmac gc [--dry-run\|--apply]` | Strictly disposable cache pruning (`uv`, `pnpm store`); defaults to `--dry-run` (add `--include-extended` for `brew cleanup` / unavailable Xcode simulators) |
| `devmac ack [<rule-id>\|--clear]` | Acknowledge completed manual GUI checks (`security.dev-tools`, `spotlight.privacy-guide`) |
| `devmac open-panes [pane]` | Open System Settings panes (`spotlight --copy --reveal`, `devtools`, `local-network`, `fda`, `accessibility`, `automation`, `all`) |
| `devmac unquarantine <path>...` | Recursively strip `com.apple.quarantine` from specific trusted tools or fixtures (blocks broad system/user roots and inspects `codesign` status) |
| `devmac awake -- <cmd>` | Run a command under `caffeinate -dims` in the foreground TTY |
| `devmac completions <zsh\|bash\|fish>` | Print shell completion script |

## Architecture: 2 Base Profiles + 3 Optional Layers

`devmac` separates **safe base profiles** (zero security weakening, zero lifestyle breakages) from **three orthogonal optional layers** (explicit host-role, toolchain/hardware, or personal-UX tradeoffs).

### Base Profiles

| Profile | Audience | Included Scope |
|---|---|---|
| `standard` *(default)* | Any dev Mac (personal laptop, desktop, or corporate Mac) | Xcode CLT & Rosetta 2 checks, `~/DevBuild.noindex` + Spotlight Privacy guide, Developer Tools (`Privacy_DevTools`), `DevToolsSecurity` + `_developer` group, update-safe Touch ID `sudo` (only wires `pam_reattach.so` when root-owned, e.g. `/Library/PAM/pam_reattach.so`), Application Firewall audit, Time Machine cache exclusions, iCloud workspace hazard audit, `.DS_Store` off on USB/network, `maxfiles` `65536/524288` LaunchDaemon + shell `ulimit`, CrashReporter dialogs off, Git macOS perf (`fsmonitor`, `untrackedCache`, `precomposeUnicode`, `manyFiles`). |
| `agentic` | Daily-driver Macs running coding agents & parallel toolchains | `standard` + App Nap disabled on detected terminals & IDEs, macOS 15/26 Local Network privacy pre-flight (`dns-sd`), optional scoped TCC review panes (FDA/Accessibility/Automation), and `HOMEBREW_NO_AUTO_UPDATE=1` / `HOMEBREW_NO_ANALYTICS=1` / `HOMEBREW_NO_ENV_HINTS=1`. |

### Layer 1 · Host Role & Compute

| Flag | Rules | Best For | Tradeoff |
|---|---|---|---|
| `--role laptop` *(default)* | — | Daily-driver MacBooks | Battery & AC sleep untouched; use per-command `devmac awake -- <cmd>`. |
| `--role workstation` *(`--always-on`)* | `power.ac-awake` | Docked laptops, Mac Studio, overnight runners | AC `sleep=0 displaysleep=30 powernap=0 ttyskeepawake=1` (battery untouched). |
| `--role headless` | `power.ac-awake`, `headless.*` | Dedicated Mac mini / CI / overnight agent nodes | Adds `autorestart=1`, `womp=1`, disables unattended OS auto-reboots, plus read-only FileVault (`fdesetup authrestart`) and SSH key-only hardening audits (never mutates `/etc/ssh` automatically; confirm you hold the matching private key on your client and test key login in a second shell before disabling SSH passwords manually). |
| `--high-power` | `power.high-power` | Max/Ultra MacBook Pro, Mac Studio, M4 Pro mini | Sets `pmset -c powermode 2` on supported Macs (louder fans, higher AC draw). |

### Layer 2 · Toolchains & Shared APFS Offload

| Flag | Rules | Purpose & Tradeoff |
|---|---|---|
| `--ext-volume /Volumes/<APFS>` | `ext.volume-prep` | Shared external APFS SSD offload (rejects ExFAT/FAT32/NTFS & `<10 GiB` free), creates `.noindex` layout for builds/caches/models/worktrees, disables Spotlight & Time Machine on the volume. Shell env caches auto-fallback to `~/DevBuild.noindex` in new shells (or after reloading your shell env script) when unplugged; persistent bindings switch incrementally via `devmac ext pause\|resume` with APFS/UUID checks (run `devmac ext resume` before `devmac revert`). |
| `--rust` | `rust.*` | Cargo 1.91+ `build.build-dir` (`{workspace-path-hash}`), `sccache`/`kache`/`zccache` + stable-`TMPDIR` LaunchAgent, hardware concurrency caps, Cargo cache GC & SSD-friendly debug profile. |
| `--xcode` | `xcode.*` | Relocates `DerivedData` to `.noindex`/ext APFS, RAM-aware `IDEBuildOperationMaxNumberOfConcurrentCompileTasks`, build duration timer, SwiftPM/CoreSimulator TM exclusions & stale simulator audit. |
| `--caches` | `caches.*` | Mount-aware offload for `GOCACHE`/`GOMODCACHE`, `UV_CACHE_DIR` (`UV_LINK_MODE=clone`), `PIP_CACHE_DIR`, `npm`, `bun`, shared `PLAYWRIGHT_BROWSERS_PATH`, `HOMEBREW_CACHE`, and CMake `sccache`/`ccache` launchers (preserves `pnpm` same-volume hardlinks). |
| `--containers` | `containers.*` | Excludes Docker Desktop / OrbStack / Podman / Colima VM disks from Time Machine snapshots, audits VirtioFS / VM RAM >50% / `DOCKER_HOST` conflicts, exports `DOCKER_BUILDKIT=1` & `COMPOSE_BAKE=1`. |
| `--local-ai` *(+ `--gpu-wired-gb`)* | `local-ai.*` | Boot-persistent `iogpu.wired_limit_mb` LaunchDaemon on `>=24 GiB` Apple Silicon (default `min(75% RAM, RAM - 8 GiB)` with strict OS floor; note: wired GPU memory cannot be paged — loading an oversized model near the cap can freeze WindowServer or panic macOS), mount-aware `OLLAMA_MODELS`/`HF_HUB_CACHE` offload (keeps HF auth local), `OLLAMA_FLASH_ATTENTION=1`, `OLLAMA_KV_CACHE_TYPE=q8_0`, App Nap off on Ollama/LM Studio. |
| `--jvm-mobile` | `jvm.*` | Mount-aware `PUB_CACHE`, `CP_HOME_DIR`, `ANDROID_AVD_HOME`, AVD/Gradle TM exclusions (keeps `~/.gradle` coherent), hardware-sized `~/.gradle/gradle.properties` heap & worker caps, and mobile SDK bloat audit. |

### Layer 3 · Craft, Ergonomics & System Tuning

| Flag | Rules | Purpose & Tradeoff |
|---|---|---|
| `--agent-budget` | `agent.*` | Hardware-sized `GOMAXPROCS`, `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS`, `MAKEFLAGS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `UV_CONCURRENT_BUILDS`, `Worktrees.noindex` root + TM exclusion, `maxproc` & zombie headless-browser audit. |
| `--net-dev` | `net.*` | Boot-persistent localhost socket tuning (`kern.ipc.somaxconn=4096`, `net.inet.ip.portrange.first=32768`), `~/.config/devmac/ssh_mux.conf` multiplexing (`0600`, `IgnoreUnknown UseKeychain`, `ControlPath ~/.ssh/cm-%C`) appended after a trailing `Host *` boundary at the bottom of `~/.ssh/config`, and `/etc/hosts` `.local` mDNS 5s-stall audit. |
| `--git-pro` | `git.*` | Offline global Git defaults (`diff.algorithm=histogram`, `merge.conflictStyle=zdiff3`, `rerere.enabled=true`, `fetch.prune=true`, `branch.sort=-committerdate`), plus read-only `git maintenance` and `osxkeychain`/SSH-signing audits (does not enable hourly background remote prefetch automatically). |
| `--desktop-qol` | `desktop.*` | Five independently skippable UX rules: `desktop.finder`, `desktop.key-repeat`, `desktop.typing` (fast repeat + smart-quotes/dashes off + Full Keyboard Access), `desktop.save-local` (save to disk not iCloud, expanded panels, current-folder Finder search, `~/Screenshots`), and `desktop.snappy-ui` (Dock delay `0`, `Ctrl+Cmd+Drag`). |
| `--quiet-cli` | `dev.quiet-cli-env` | Exports `DO_NOT_TRACK=1`, Next/Turbo/Nuxt/Astro/Expo/Storybook/.NET/HashiCorp telemetry opt-outs, and disables pip/npm update-banner/fund noise. |
| `--storage-gc` | `storage.gc-agent` | Weekly Sunday 03:30 user LaunchAgent pruning strictly disposable caches (`uv`, `pnpm store`) logging to `~/.config/devmac/logs/gc.log`. Never deletes installed brew formulas, simulators, or source files. |

### Transparent Composable Presets (`--preset`)

Presets expand transparently into explicit `profile + role + modules` in `--dry-run`, `devmac list --all`, and `~/.config/devmac/profile.json`:

```bash
# Daily-driver coding-agent MacBook
devmac apply --preset laptop --dry-run

# Docked multi-agent workstation + shared external APFS SSD + Rust & Xcode packs
devmac apply --preset agent-workstation --ext-volume /Volumes/DevSSD --rust --xcode --dry-run

# Dedicated Mac mini CI / overnight runner
devmac apply --preset ci-mini --dry-run

# High-RAM Mac Studio for local LLMs + coding agents
devmac apply --preset ai-studio --ext-volume /Volumes/DevSSD --dry-run
```

## Declarative Host Manifest (`profile.json`)

Live `devmac apply` and `devmac wizard` save this Mac's declared posture to `~/.config/devmac/profile.json` (disable with `--no-save-manifest`). Afterward:

- Bare `devmac status` and `devmac audit` automatically detect drift against your declared posture (e.g., after macOS point updates).
- Pass `--config /path/to/host-profile.json` to version and apply shared team or fleet manifests across Macs.
- Pass `--no-manifest` to ignore the saved manifest on a single run (also skips overwriting `profile.json` unless you explicitly pass `--save-manifest`).

## Shell & Dotfile Support

Detects `$SHELL` (`zsh`, `bash`, or `fish`) and inspects live env plus `~/.config/zsh/conf.d/*.zsh` and `~/.config/fish/conf.d/*.fish`. Pass `--no-shell-rc` to skip editing `~/.zshrc` or `~/.bash_profile` when dotfiles are managed declaratively (Nix, Chezmoi, GNU Stow).

## Documentation

- [AGENTS.md](AGENTS.md) — Agent protocol for guiding users through `devmac` and repo maintenance rules.
- [SECURITY.md](SECURITY.md) — Threat model, private `0700` staging, fail-safe guards, and complete list of `sudo` operations.
- [docs/SETTINGS-MATRIX.md](docs/SETTINGS-MATRIX.md) — Complete 58-rule matrix and deprecated macOS myths explicitly avoided.
- [docs/RUST-CACHING-RESEARCH.md](docs/RUST-CACHING-RESEARCH.md) — 2026 comparison of Cargo `build.build-dir`, `sccache`, `kache`, `zccache`, Cargo cache GC, and Apple Silicon linkers.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
