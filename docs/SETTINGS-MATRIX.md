# macOS Developer & Agentic Workflow Settings Matrix

> Verified against modern macOS (**Sequoia 15** & **Tahoe 26**, Apple Silicon, APFS).
> Every rule implemented by `yolomac` distinguishes **automatic CLI application**, **guided System Settings handoff** (where SIP/TCC intentionally blocks silent CLI edits), and **read-only hazard audits**.

## Automation Legend

| Mode | Meaning |
|---|---|
| **Auto (User)** | Applied cleanly via CLI with no `sudo`, idempotent, and fully reversible via `yolomac revert`. |
| **Auto (sudo)** | Applied cleanly via CLI with `sudo`, idempotent, and fully reversible via `yolomac revert`. |
| **Guided GUI** | macOS SIP/TCC blocks silent CLI mutation; `yolomac` opens the exact `x-apple.systempreferences:` deep-link pane, lists detected apps/paths, and verifies where possible. |
| **Audit / Warn** | Read-only hazard detection with actionable remediation. |

---

## 1. Spotlight & Metadata Indexing

| Rule ID | Setting / Action | Footgun It Solves | Mechanism | Automation | Reversible | Profile |
|---|---|---|---|---|---|---|
| `spotlight.noindex-root` | Create `~/DevBuild.noindex` managed scratch/build dir | Spotlight skips `*.noindex` natively on modern APFS with no sudo or GUI | `mkdir -p ~/DevBuild.noindex` + shell hint | Auto (User) | Yes | `standard` |
| `spotlight.privacy-guide` | Exclude existing dev & cache dirs from Spotlight Privacy | `mds_stores` thrashes CPU & SSD indexing `~/Developer`, `~/apps`, `~/projects`, `~/.cargo`, `~/.npm`, `DerivedData`, etc. | Deep-link `x-apple.systempreferences:com.apple.Spotlight-Settings.extension` + detected directory checklist | Guided GUI | Yes | `standard` |
| `spotlight.ext-volume` | Disable Spotlight on selected external APFS build volume | Prevents `mds_stores` indexing storms and volume-ejection locks | `sudo mdutil -i off /Volumes/<ext>` | Auto (sudo) | Yes (`-i on`) | Rust/Ext module |
| `spotlight.global-disable` | Disable Spotlight indexing on boot volume (`/`) | Eliminates all `mds` activity *(trade-off: disables Cmd+Space app/Mail/Settings search)* | `sudo mdutil -a -i off` | Auto (sudo) | Yes (`-a -i on`) | `yolo` (explicit opt-in) |

---

## 2. Security, Gatekeeper, XProtect & TCC

| Rule ID | Setting / Action | Footgun It Solves | Mechanism | Automation | Reversible | Profile |
|---|---|---|---|---|---|---|
| `security.dev-tools` | Enable Developer Tools (`Privacy_DevTools`) | `syspolicyd`/XProtect scans every freshly compiled binary (2x–10x slowdown on `cargo test`/`nextest`/`go test`) | `sudo spctl developer-mode enable-terminal` + detect installed terminals, IDEs, and multiplexers (`tmux`/`zellij`) → deep-link `?Privacy_DevTools` | Auto (Terminal) + Guided GUI | Yes | `standard` |
| `security.devtools-security` | Enable `DevToolsSecurity` & `_developer` group | Stops password prompts for `lldb`, `dtrace`, `Instruments`, `samply`, `cargo-flamegraph` | `sudo DevToolsSecurity -enable` + `sudo dseditgroup -o edit -a $USER -t user _developer` | Auto (sudo) | Yes | `standard` |
| `security.touchid-sudo` | Enable update-safe Touch ID for `sudo` | Eliminates repetitive password prompts during local dev & setup | `/etc/pam.d/sudo_local` copied from Apple's `/etc/pam.d/sudo_local.template` (`pam_tid.so`) | Auto (sudo) | Yes | `standard` |
| `security.local-network` | Pre-flight Local Network privacy (macOS 15/26) | CLI agents & dev servers binding LAN/mDNS fail silently with `EHOSTUNREACH` | Trigger prompt once (`dns-sd -B _ssh._tcp local`, 2s) + System Settings deep-link | Guided GUI + Trigger | Yes | `agentic` |
| `security.tcc-preflight` | Pre-flight Full Disk Access, Accessibility & Automation | Modal TCC dialogs hang unattended agent runs | Detect host apps → open `?Privacy_AllFiles`, `?Privacy_Accessibility`, `?Privacy_Automation` | Guided GUI | Yes | `agentic` |
| `security.brew-no-quarantine` | Export `HOMEBREW_CASK_OPTS="--no-quarantine"` | Stops downloaded CLIs & browser drivers from tripping `com.apple.quarantine` | Managed block in `~/.config/yolomac/env.zsh` + `yolomac unquarantine <path>` | Auto (User) | Yes | `agentic` |
| `security.firewall-audit` | Audit macOS Application Firewall posture | Surfaces unexpected local server blocks without blindly disabling firewall | `/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate` | Audit / Warn | N/A | `standard` |
| `security.ls-quarantine-off` | Suppress LaunchServices "downloaded from Internet" alert | Removes extra confirmation popup on downloaded tools *(does not bypass notarization)* | `defaults write com.apple.LaunchServices LSQuarantine -bool false` | Auto (User) | Yes | `yolo` |

---

## 3. Storage, APFS, Time Machine & iCloud

| Rule ID | Setting / Action | Footgun It Solves | Mechanism | Automation | Reversible | Profile |
|---|---|---|---|---|---|---|
| `storage.tm-exclusions` | Exclude heavy dev caches & build dirs from Time Machine | Stops hourly local APFS snapshots from pinning deleted 50–200 GB `target/`/`node_modules/`/`DerivedData/` trees on internal SSD | `tmutil addexclusion` (sticky) or `sudo tmutil addexclusion -p` (fixed-path) on existing caches (`DerivedData`, `.cargo`, `.rustup`, `.npm`, `.pnpm-store`, `.cache`, `go/pkg`, `.gradle`, `DevBuild.noindex`) | Auto (User / sudo) | Yes | `standard` |
| `storage.tm-ext-volume` | Exclude external build volume from Time Machine | Prevents TM from scanning ephemeral external build SSD | `sudo tmutil addexclusion -v /Volumes/<ext>` | Auto (sudo) | Yes | Rust/Ext module |
| `storage.icloud-audit` | Detect dev folders inside iCloud-synced `Desktop`/`Documents` | `bird`/`cloudd` thrashing `.git` objects & `node_modules` causes corruption & SSD churn | Checks `~/Library/Mobile Documents` sync state & workspace paths | Audit / Warn | N/A | `standard` |
| `storage.dsstore-off` | Disable `.DS_Store` creation on USB & network volumes | Stops Finder from polluting external build drives & shares | `defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true` & `DSDontWriteUSBStores -bool true` | Auto (User) | Yes | `standard` |
| `storage.dev-finder-qol` | Developer Finder & key-repeat defaults | Hidden dotfiles/extensions & press-and-hold accent menu slow navigation | `AppleShowAllExtensions`, `AppleShowAllFiles`, `ShowPathbar`, `ApplePressAndHoldEnabled = false` | Auto (User) | Yes | `yolo` |

---

## 4. System Limits, Concurrency & Crash Hygiene

| Rule ID | Setting / Action | Footgun It Solves | Mechanism | Automation | Reversible | Profile |
|---|---|---|---|---|---|---|
| `limits.maxfiles` | Raise `maxfiles` limit (`65536 / 524288` + `ulimit -n 65536`) | macOS `launchd` still defaults soft `maxfiles` to **256**, triggering `EMFILE` under Vite, Cargo, Playwright, and parallel agents | `/Library/LaunchDaemons/dev.yolomac.limit.maxfiles.plist` + managed shell `ulimit -n 65536` | Auto (sudo + User) | Yes | `standard` |
| `limits.crash-reporter` | Suppress Crash Reporter modal dialogs | Crashing test binaries/fuzzers pop modal dialogs during headless agent runs | `defaults write com.apple.CrashReporter DialogType -string none` | Auto (User) | Yes | `standard` |
| `limits.app-nap-off` | Disable App Nap on detected terminals & IDEs | Stops macOS throttling backgrounded terminals/IDEs running long agent loops | `defaults write <bundle-id> NSAppSleepDisabled -bool YES` | Auto (User) | Yes | `agentic` |
| `limits.pmset-ac-awake` | Prevent idle sleep on AC power (`sleep 0`, `displaysleep 30`) | Stops overnight/long agentic runs disconnecting when plugged into wall power *(battery sleep untouched)* | `sudo pmset -c sleep 0 displaysleep 30` (plus `yolomac awake -- <cmd>` using `caffeinate -dims`) | Auto (sudo) | Yes | `yolo` |

---

## 5. Git & Homebrew Hygiene

| Rule ID | Setting / Action | Footgun It Solves | Mechanism | Automation | Reversible | Profile |
|---|---|---|---|---|---|---|
| `dev.git-macos-perf` | Enable Git macOS performance & Unicode defaults | Slow `git status` on large repos/worktrees; NFD/NFC filename bugs | `git config --global` `core.fsmonitor=true`, `core.untrackedCache=true`, `core.precomposeUnicode=true`, `feature.manyFiles=true` | Auto (User) | Yes | `standard` |
| `dev.homebrew-agent-env` | Agent-friendly Homebrew env defaults | Surprise 2-minute `brew` auto-updates mid-agent-command | `HOMEBREW_NO_AUTO_UPDATE=1`, `HOMEBREW_NO_ANALYTICS=1`, `HOMEBREW_NO_ENV_HINTS=1` in `~/.config/yolomac/env.zsh` | Auto (User) | Yes | `agentic` |

---

## 6. Optional External-SSD & High-Velocity Agentic Rust Module

See [RUST-CACHING-RESEARCH.md](RUST-CACHING-RESEARCH.md) for the full 2026 comparative analysis.

| Rule ID | Setting / Action | Mechanism | Automation | Reversible |
|---|---|---|---|---|
| `rust.ext-volume-prep` | Qualify external APFS volume (refuse ExFAT/FAT32), create `.noindex` build/cache dirs, disable Spotlight & Time Machine on volume | `diskutil info -plist`, `mkdir`, `mdutil -i off`, `tmutil addexclusion -v` | Auto (sudo) | Yes |
| `rust.cargo-config` | Configure managed `~/.cargo/config.toml` block: native `build.build-dir = "<ext>/yolomac-build.noindex/{workspace-path-hash}"` (Rust ≥ 1.91) or wrapper/global fallback, pluggable `rustc-wrapper` (`sccache`/`kache`/`zccache`), hardware-sized `[build] jobs` & `[env]` thread caps (`force = false`), Cargo 1.88+ `[cache] auto-clean-frequency = "1 day"`, optional SSD-friendly `[profile.dev]` | Managed TOML block with byte-for-byte backup in state receipt | Auto (User) | Yes |
| `rust.cache-env` | Export `SCCACHE_DIR` / `SCCACHE_CACHE_SIZE` (or `KACHE_DIR` / `ZCCACHE_DIR`) + stable-`TMPDIR` `sccache` LaunchAgent (`~/Library/LaunchAgents/dev.yolomac.sccache-server.plist`) | Managed shell snippet + LaunchAgent | Auto (User) | Yes |
| `rust.nextest-audit` | Check for `cargo-nextest` and selected cache binary (`sccache`/`kache`/`zccache`) | Read-only check with exact install command | Audit / Warn | N/A |

---

## 7. Deprecated Myths Explicitly Avoided

- **`.metadata_never_index` inside subfolders**: Ignored by modern APFS Spotlight (`mds`).
- **`sudo spctl --global-disable` / `--master-disable`**: Blocked/removed from CLI in macOS Sequoia 15+.
- **Disabling SIP or mutating `TCC.db` directly**: Unsafe, breaks OS security & updates.
- **Writing `VolumeConfiguration.plist` via `defaults write`**: Risk of corrupting `.Spotlight-V100` and causing runaway `mds_stores` loops.
- **Putting Rust targets on ExFAT/FAT32 external drives**: Breaks symlinks, permissions, hardlinks, and APFS clones.
- **Global `CARGO_TARGET_DIR` for multi-agent worktrees**: Serializes parallel Cargo invocations on one workspace lock.
