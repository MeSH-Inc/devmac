# macOS Developer, Workstation & Agentic Workflow Settings Matrix

> Verified against modern macOS (**Sonoma 14**, **Sequoia 15** & **Tahoe 26**, Apple Silicon, APFS).
> Every rule implemented by `devmac` distinguishes **automatic CLI application**, **guided System Settings handoff** (where SIP/TCC intentionally blocks silent CLI edits), and **read-only hazard audits**.
> Base profiles (`standard`, `agentic`) make **zero security weakenings**; settings with host-role, hardware, toolchain, or personal-UX tradeoffs are organized into **3 orthogonal optional layers**.

## Automation Legend

| Mode | Meaning |
|---|---|
| **Auto (User)** | Applied cleanly via CLI with no `sudo`, idempotent, and fully reversible via `devmac revert`. |
| **Auto (sudo)** | Applied cleanly via CLI with `sudo`, idempotent, and fully reversible via `devmac revert`. |
| **Guided GUI** | macOS SIP/TCC blocks silent CLI mutation; `devmac` opens the exact `x-apple.systempreferences:` deep-link pane, lists detected apps/paths, and verifies where possible. |
| **Audit / Warn** | Read-only hazard detection with actionable remediation. |

---

## Base Profiles (`standard` & `agentic` — 18 Rules)

| Rule ID | Setting / Action | Mechanism | Automation | Scope |
|---|---|---|---|---|
| `prereq.xcode-clt` | Verify Xcode Command Line Tools | `xcode-select -p` | Audit | `standard` |
| `prereq.rosetta` | Verify Rosetta 2 availability on Apple Silicon | `/Library/Apple/usr/share/rosetta/rosetta` | Audit | `standard` |
| `spotlight.noindex-root` | Create `~/DevBuild.noindex` managed build root | `mkdir -p ~/DevBuild.noindex` | Auto (User) | `standard` |
| `spotlight.privacy-guide` | Exclude existing dev & cache dirs from Spotlight Privacy | System Settings deep-link + detected path checklist | Guided GUI | `standard` |
| `security.dev-tools` | Enable Developer Tools (`Privacy_DevTools`) | `sudo spctl developer-mode enable-terminal` + deep-link | Guided GUI | `standard` |
| `security.devtools-security` | Enable `DevToolsSecurity` & `_developer` group | `sudo DevToolsSecurity -enable` + `dseditgroup` | Auto (sudo) | `standard` |
| `security.touchid-sudo` | Update-safe Touch ID for `sudo` (+ root-owned `/Library/PAM/pam_reattach.so` if installed) | `/etc/pam.d/sudo_local` | Auto (sudo) | `standard` |
| `security.local-network` | Pre-flight Local Network privacy (macOS 15/26) | `dns-sd` trigger + System Settings deep-link | Guided GUI | `agentic` |
| `security.tcc-preflight` | Optional scoped TCC review (FDA, Accessibility, Automation) | Deep-links only (never mutates `TCC.db`) | Guided GUI | `agentic` |
| `security.firewall-audit` | Audit macOS Application Firewall posture | `socketfilterfw --getglobalstate` | Audit | `standard` |
| `storage.tm-exclusions` | Exclude dev caches & build roots from Time Machine | `tmutil addexclusion` | Auto (User) | `standard` |
| `storage.icloud-audit` | Detect git repos inside iCloud-synced Desktop/Documents | Inspect `~/Library/Mobile Documents` | Audit | `standard` |
| `storage.dsstore-off` | Disable `.DS_Store` on USB & network volumes | `com.apple.desktopservices` `DSDontWrite*Stores` | Auto (User) | `standard` |
| `limits.maxfiles` | Raise `maxfiles` limit (`65536 / 524288` + non-lowering `ulimit -Sn 65536`) | `/Library/LaunchDaemons/dev.devmac.limit.maxfiles.plist` + shell | Auto (sudo) | `standard` |
| `limits.crash-reporter` | Suppress Crash Reporter modal dialogs | `com.apple.CrashReporter DialogType=none` | Auto (User) | `standard` |
| `limits.app-nap-off` | Disable App Nap on detected terminals & IDEs | `<bundle-id> NSAppSleepDisabled=true` | Auto (User) | `agentic` |
| `dev.git-macos-perf` | Git macOS perf & Unicode (`fsmonitor`, `untrackedCache`, `precomposeUnicode`, `manyFiles`) | `git config --global` | Auto (User) | `standard` |
| `dev.homebrew-agent-env` | Agent-friendly Homebrew env (`NO_AUTO_UPDATE`, `NO_ANALYTICS`, `NO_ENV_HINTS`) | Managed shell env (`~/.config/devmac/env.*`) | Auto (User) | `agentic` |

---

## Layer 1 · Host Role & Compute (6 Rules)

| Rule ID | Setting / Action | Mechanism | Automation | Module |
|---|---|---|---|---|
| `power.ac-awake` | Keep AC-powered Mac awake (battery untouched) | `sudo pmset -c sleep 0 displaysleep 30 powernap 0 ttyskeepawake 1` | Auto (sudo) | `--role workstation` (`--always-on`) |
| `power.high-power` | Enable AC High Power Mode on supported Apple Silicon Macs | `sudo pmset -c powermode 2` | Auto (sudo) | `--high-power` |
| `headless.power-resilience` | Auto-restart after power loss & Wake-on-LAN (AC power) | `sudo pmset -c autorestart 1 womp 1` | Auto (sudo) | `--role headless` |
| `headless.update-guard` | Prevent unattended 3 AM macOS auto-reboots | `sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false` | Auto (sudo) | `--role headless` |
| `headless.filevault-audit` | FileVault headless-reboot readiness (`fdesetup authrestart`) | `fdesetup status` | Audit | `--role headless` |
| `headless.ssh-hardening` | Audit Remote Login SSH key-only hardening posture (never mutates `/etc/ssh`) | `ssh-keygen -lf`, `sshd -T` | Audit | `--role headless` |

---

## Layer 2 · Toolchains & Shared APFS Offload (18 Rules)

| Rule ID | Setting / Action | Mechanism | Automation | Module |
|---|---|---|---|---|
| `ext.volume-prep` | Qualify external APFS SSD (reject ExFAT/FAT32), create `.noindex` roots, disable Spotlight & TM | `diskutil info -plist`, `mkdir`, `mdutil -i off`, `tmutil addexclusion -v` | Auto (sudo) | `--ext-volume` |
| `rust.cargo-config` | Cargo 1.91+ `build.build-dir`, `rustc-wrapper`, hardware jobs, Cargo 1.88+ GC, SSD debug profile | Managed `~/.cargo/config.toml` block (with conflict guard) | Auto (User) | `--rust` |
| `rust.cache-env` | Mount-aware `SCCACHE_DIR`/`KACHE_DIR`/`ZCCACHE_DIR` + stable-`TMPDIR` `sccache` LaunchAgent | Managed shell env + `~/Library/LaunchAgents/dev.devmac.sccache-server.plist` | Auto (User) | `--rust` |
| `rust.tooling-audit` | Check Cargo 1.91+, cache binary, `cargo-nextest`, `cargo-binstall`, `cargo-hakari`, `cargo-sweep` | Read-only audit | Audit | `--rust` |
| `xcode.derived-data` | Relocate `DerivedData` to `.noindex`/ext APFS, show build duration, exclude Xcode/SwiftPM TM caches | `com.apple.dt.Xcode` defaults + `tmutil addexclusion` | Auto (User) | `--xcode` |
| `xcode.compile-concurrency` | Cap concurrent Swift/Clang compile tasks by RAM & P-cores | `IDEBuildOperationMaxNumberOfConcurrentCompileTasks` | Auto (User) | `--xcode` |
| `xcode.storage-audit` | Audit unavailable CoreSimulator runtimes & iOS `DeviceSupport` bloat | `xcrun simctl list devices unavailable` + folder checks | Audit | `--xcode` |
| `caches.multi-stack-offload` | Mount-aware offload for Go, `uv` (`UV_LINK_MODE=clone`), `pip`, `npm`, `bun`, Playwright, Homebrew | Managed mount-aware shell env + `go env -w` (preserves `pnpm` hardlinks) | Auto (User) | `--caches` |
| `caches.cmake-launcher` | Auto-detect `sccache`/`ccache` for CMake `CMAKE_C/CXX_COMPILER_LAUNCHER` | Managed shell env | Auto (User) | `--caches` |
| `containers.vm-tm-exclusions` | Exclude Docker, OrbStack, Podman, Colima VM disk images from Time Machine | `tmutil addexclusion` | Auto (User) | `--containers` |
| `containers.runtime-audit` | Audit VirtioFS, static VM RAM >50%, and `DOCKER_HOST` conflicts | Inspect Docker settings JSON & env | Audit | `--containers` |
| `containers.buildkit-env` | Enable `DOCKER_BUILDKIT=1` & `COMPOSE_BAKE=1` | Managed shell env | Auto (User) | `--containers` |
| `local-ai.gpu-wired-limit` | Raise Apple Silicon `iogpu.wired_limit_mb` (`min(75% RAM, RAM - 8 GiB)` on `>=24 GiB` Macs; wired memory is non-pageable) | `/Library/LaunchDaemons/dev.devmac.sysctl.iogpu.plist` + `sysctl` | Auto (sudo) | `--local-ai` |
| `local-ai.model-offload` | Mount-aware `OLLAMA_MODELS` & `HF_HUB_CACHE` offload + TM exclusion (keeps HF auth token local) | Managed mount-aware shell env + `tmutil` | Auto (User) | `--local-ai` |
| `local-ai.ollama-tuning` | `OLLAMA_FLASH_ATTENTION=1`, `OLLAMA_KV_CACHE_TYPE=q8_0` & App Nap off on Ollama / LM Studio | Managed shell env + `defaults write` | Auto (User) | `--local-ai` |
| `jvm.cache-offload` | Mount-aware `PUB_CACHE`, `CP_HOME_DIR`, `ANDROID_AVD_HOME` + AVD/Gradle TM exclusions (keeps `~/.gradle` coherent) | Managed mount-aware shell env + `tmutil` | Auto (User) | `--jvm-mobile` |
| `jvm.gradle-tuning` | Hardware-sized Gradle heap (`-Xmx`), worker cap, parallel & build cache | Managed `~/.gradle/gradle.properties` block | Auto (User) | `--jvm-mobile` |
| `jvm.mobile-audit` | Audit Android SDK/AVDs, Gradle wrapper dists & `ANDROID_HOME` | Read-only audit | Audit | `--jvm-mobile` |

---

## Layer 3 · Craft, Ergonomics & System Tuning (16 Rules)

| Rule ID | Setting / Action | Mechanism | Automation | Module |
|---|---|---|---|---|
| `agent.concurrency-env` | Hardware-sized `GOMAXPROCS`, `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS`, `MAKEFLAGS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `UV_CONCURRENT_BUILDS` | Managed shell env | Auto (User) | `--agent-budget` |
| `agent.worktrees-root` | Create Spotlight/TM-excluded `Worktrees.noindex` (or `<ext>/devmac-worktrees.noindex`) + `DEVMAC_WORKTREES_DIR` | `mkdir`, `tmutil`, mount-aware shell env | Auto (User) | `--agent-budget` |
| `agent.process-audit` | Audit `kern.maxprocperuid` headroom & orphaned headless browser workers | `sysctl`, `ps` | Audit | `--agent-budget` |
| `net.socket-tuning` | Raise localhost `kern.ipc.somaxconn=4096` & `net.inet.ip.portrange.first=32768` | `/Library/LaunchDaemons/dev.devmac.sysctl.net.plist` + `sysctl` | Auto (sudo) | `--net-dev` |
| `net.ssh-mux` | `~/.config/devmac/ssh_mux.conf` (`ControlMaster auto`, `sun_path`-safe `ControlPath ~/.ssh/cm-%C` / `~/.ssh/%C`, `ControlPersist 10m`, `IgnoreUnknown UseKeychain`, `UseKeychain yes`, `0600`) after trailing `Host *` boundary in `~/.ssh/config` | Managed SSH drop-in + bottom `Host *` + `Include` | Auto (User) | `--net-dev` |
| `net.mdns-audit` | Audit `/etc/hosts` for `.local` mDNS 5-second stall traps & IPv4/IPv6 `localhost` | Read `/etc/hosts` | Audit | `--net-dev` |
| `git.workflow-pro` | `diff.algorithm=histogram`, `merge.conflictStyle=zdiff3`, `rerere`, `fetch.prune`, `branch.sort=-committerdate` | `git config --global` | Auto (User) | `--git-pro` |
| `git.maintenance` | Audit background `git maintenance` registration on workspace repos (opt in selectively; prefetch fetches remotes hourly) | Read-only audit (`maintenance.repo` & launchd plists) | Audit | `--git-pro` |
| `git.auth-audit` | Audit `credential.helper=osxkeychain`, SSH commit signing, `delta` & `gh` | Read-only audit | Audit | `--git-pro` |
| `desktop.finder` | Show filename extensions, dotfiles, and Finder path bar | `defaults write` | Auto (User) | `--desktop-qol` |
| `desktop.key-repeat` | Enable editor key-repeat (`ApplePressAndHoldEnabled=false`; disables long-press accents) | `defaults write` | Auto (User) | `--desktop-qol` |
| `desktop.typing` | Fast `KeyRepeat=2`/`InitialKeyRepeat=15`, disable smart quotes/dashes/auto-period/auto-correct, `AppleKeyboardUIMode=2` | `defaults write` | Auto (User) | `--desktop-qol` |
| `desktop.save-local` | Save to disk (not iCloud), expanded Save/Print sheets, Finder current-folder search/folders-first/status bar, `~/Screenshots` | `defaults write` + `mkdir` | Auto (User) | `--desktop-qol` |
| `desktop.snappy-ui` | Dock `autohide-delay=0` / `0.15`, `expose-animation-duration=0.1`, `Ctrl+Cmd+Drag` windows | `defaults write` | Auto (User) | `--desktop-qol` |
| `dev.quiet-cli-env` | Cross-ecosystem CLI telemetry & update-banner suppression (`DO_NOT_TRACK=1`, Next/Turbo/Expo/dotnet/pip/npm) | Managed shell env | Auto (User) | `--quiet-cli` |
| `storage.gc-agent` | Weekly Sunday 03:30 strictly disposable cache-only pruning LaunchAgent (`uv`, `pnpm store`; mount-aware env, active-process skip, 1 MiB log rotation) | `~/Library/LaunchAgents/dev.devmac.storage-gc.plist` | Auto (User) | `--storage-gc` |

---

## Deprecated Myths & Anti-Patterns Explicitly Avoided

- **RAM disks (`hdiutil ... ram://`) for builds:** On Apple Silicon unified memory + fast NVMe + APFS buffer cache, pinning wired RAM for a RAM disk shrinks the OS page cache and hurts parallel builds.
- **Disabling swap / `dynamic_pager` or running `sudo purge` on a timer:** Blocked by SIP or destroys hot disk cache, making subsequent compiles slower.
- **`nvram boot-args="serverperfmode=1"` or disabling SIP-protected system LaunchAgents (`photoanalysisd`, `bird`, `cloudd`):** Requires Recovery OS / breaks across OS updates.
- **`HOMEBREW_CASK_OPTS="--no-quarantine"` & `LSQuarantine=false`:** Removed in Homebrew 5.0+ / ignored on modern macOS. Use `devmac unquarantine <path>` for specific trusted binaries.
- **`.metadata_never_index` inside subfolders, disabling boot Spotlight (`mdutil -i off /`), & mutating `VolumeConfiguration.plist`:** Ignored on modern APFS, breaks Cmd+Space/Finder/Settings search, or risks corrupting `.Spotlight-V100` (`devmac` uses `*.noindex` roots and guided Spotlight Privacy exclusions instead).
- **`sudo spctl --global-disable` / `--master-disable`, disabling SIP, or mutating `TCC.db`:** Unsafe / blocked in macOS 15+.
- **Global `NODE_OPTIONS=--max-old-space-size=...`:** Applies to every short-lived Node subprocess and can worsen OOM pressure under parallel workers.
- **Putting build caches, `DerivedData`, or `target/` on ExFAT/FAT32/NTFS external drives:** Breaks symlinks, permissions, hardlinks, and APFS copy-on-write clones.
- **Moving `pnpm`'s content store onto a different volume than workspaces:** Forces full copies instead of hardlinks (`--caches` intentionally leaves `pnpm` store on the workspace volume).
