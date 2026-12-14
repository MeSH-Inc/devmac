# yolomac

macOS CLI that audits, applies, and reverts common developer and agentic-workflow settings (macOS 14 Sonoma, 15 Sequoia, and 26 Tahoe).

Default macOS settings index build directories with Spotlight (`mds_stores`), scan every newly compiled test binary with `syspolicyd`/XProtect, cap `launchd` soft file descriptors at `256`, retain deleted `target/` and `node_modules/` directories in hourly Time Machine local snapshots, throttle backgrounded terminals via App Nap, and silently drop local-network traffic from CLI tools. `yolomac` packages the verified fixes into three opt-in profiles (`standard`, `agentic`, `yolo`), previews every change with `--dry-run`, records pre-change backups for `yolomac revert`, and optionally configures an external APFS SSD for Rust builds and compiler caching.

It makes no network requests, collects no telemetry, and never disables SIP, edits `TCC.db`, or mutates Spotlight's internal `VolumeConfiguration.plist`. Settings that macOS restricts to GUI consent open the exact System Settings pane instead.

## Install

Pre-built universal (`arm64` + `x86_64`), Developer ID signed, Apple-notarized binary (no Xcode Command Line Tools required):

```bash
brew install MeSH-Inc/tap/yolomac
```

Or build from source (macOS 14+, Swift 6+):

```bash
git clone https://github.com/MeSH-Inc/yolomac.git
cd yolomac
make install-local   # installs to ~/.local/bin/yolomac
```

## Quickstart

```bash
# Read-only audit
yolomac audit --profile agentic --rust

# Dry-run preview
yolomac apply --profile agentic --dry-run

# Interactive setup wizard
yolomac wizard

# Inspect or revert saved changes
yolomac receipts
yolomac revert --dry-run
yolomac revert           # or: yolomac revert --all
```

## For AI agents

See [AGENTS.md](AGENTS.md) for the step-by-step protocol coding agents should follow when auditing a user's Mac, handling `sudo` and existing dotfiles safely, walking through manual System Settings panes, and verifying rollback receipts.

## Subcommands

| Command | Purpose |
|---|---|
| `yolomac wizard` | Interactive one-time setup wizard (default when run with no args on a TTY) |
| `yolomac audit` | Read-only check (`--profile`, `--rust`, `--strict`, `--json`) |
| `yolomac apply` | Preview and apply rules (`--dry-run`, `--yes`, `--no-sudo`, `--no-shell-rc`, `--only`, `--skip`) |
| `yolomac revert` | Undo the latest active receipt (or `--all` / `--receipt <path>`) |
| `yolomac receipts` | List saved apply receipts and their active/reverted state |
| `yolomac list` | Tabulate all rules, profiles, and automation modes |
| `yolomac volumes` | Inspect mounted external drives for APFS qualification (rejects ExFAT/FAT32 and read-only drives) |
| `yolomac rust <status\|pause\|resume>` | Inspect Rust routing and `sccache` telemetry, or pause/resume external SSD `build-dir` when travelling |
| `yolomac ack [<rule-id>\|--clear]` | Acknowledge completed manual GUI checks (`security.dev-tools`, `spotlight.privacy-guide`) |
| `yolomac open-panes [pane]` | Open System Settings panes (`spotlight --copy --reveal`, `devtools`, `local-network`, `fda`, `accessibility`, `automation`, `all`) |
| `yolomac unquarantine <path>...` | Recursively strip `com.apple.quarantine` from downloaded tools or fixtures |
| `yolomac awake -- <cmd>` | Run a command under `caffeinate -dims` in the foreground TTY |
| `yolomac completions <zsh\|bash\|fish>` | Print shell completion script |

## Profiles

| Profile | Included Scope |
|---|---|
| `standard` *(default)* | Xcode CLT and Rosetta 2 checks, Spotlight `~/DevBuild.noindex` + Privacy guide, Developer Tools (`Privacy_DevTools`), `DevToolsSecurity` + `_developer` group, update-safe Touch ID `sudo` (auto-detects `pam_reattach.so` for `tmux`), Time Machine cache exclusions, iCloud workspace hazard audit, `.DS_Store` off on USB/network, `maxfiles` `65536/524288` LaunchDaemon + shell `ulimit`, CrashReporter dialogs off, Git macOS perf (`fsmonitor`, `untrackedCache`, `precomposeUnicode`, `manyFiles`). |
| `agentic` | `standard` + App Nap disabled on detected terminals and IDEs, macOS 15/26 Local Network privacy pre-flight (`dns-sd`), TCC pre-flight panes, `HOMEBREW_CASK_OPTS="--no-quarantine"`, and `HOMEBREW_NO_AUTO_UPDATE=1`. |
| `yolo` | `agentic` + LaunchServices quarantine dialog off (`LSQuarantine=false`), AC-power idle sleep off (`pmset -c sleep 0 displaysleep 30`, battery unchanged), and developer Finder/key-repeat defaults. Boot-volume Spotlight disable requires an additional explicit `--disable-boot-spotlight` flag. |

## Optional External-SSD & Rust Module

Offloads Rust intermediate build writes onto an external APFS volume without sharing a single Cargo lock across parallel workspaces or git worktrees:

```bash
# Inspect mounted external drives (requires writable APFS >= 10 GiB)
yolomac volumes

# Dry-run external APFS Rust setup (Cargo 1.91+ build.build-dir + sccache)
yolomac apply --profile agentic --rust \
  --ext-volume /Volumes/DevSSD \
  --rust-cache sccache \
  --dry-run

# Alternative: zero-copy APFS reflink/hardlink caching with kache
yolomac apply --profile agentic --rust \
  --ext-volume /Volumes/DevSSD \
  --rust-cache kache \
  --dry-run

# Temporarily fall back to local ~/DevBuild.noindex when unplugging the external SSD
yolomac rust pause
yolomac rust resume
```

## Shell & Dotfile Support

Detects `$SHELL` (`zsh`, `bash`, or `fish`) and inspects the live environment plus `~/.config/zsh/conf.d/*.zsh` and `~/.config/fish/conf.d/*.fish` during audits. Pass `--no-shell-rc` to skip editing `~/.zshrc` or `~/.bash_profile` when dotfiles are managed declaratively (Nix, Chezmoi, GNU Stow).

## Documentation

- [AGENTS.md](AGENTS.md) — Agent protocol for guiding users through `yolomac` and repo maintenance rules.
- [SECURITY.md](SECURITY.md) — Threat model, private `0700` staging, and complete list of `sudo` operations.
- [docs/SETTINGS-MATRIX.md](docs/SETTINGS-MATRIX.md) — Settings matrix and deprecated macOS advice avoided.
- [docs/RUST-CACHING-RESEARCH.md](docs/RUST-CACHING-RESEARCH.md) — 2026 comparison of Cargo `build.build-dir`, `sccache`, `kache`, `zccache`, Cargo cache GC, and Apple Silicon linkers.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
