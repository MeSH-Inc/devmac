# yolomac

**One-time macOS developer & agentic workflow setup CLI.**

macOS defaults—aggressive Spotlight indexing (`mds_stores`), per-binary `syspolicyd`/XProtect scans on freshly compiled tests, a `256` soft `launchd` file-descriptor ceiling, hourly local Time Machine APFS snapshots pinning deleted `target/`/`node_modules/` directories, App Nap throttling backgrounded terminals, and silent Local Network privacy drops—create severe drag and SSD wear during modern agentic development.

`yolomac` audits your Mac, shows a transparent dry-run plan, applies verified **macOS 14 (Sonoma), 15 (Sequoia), and 26 (Tahoe)** fixes across three tiered profiles, saves timestamped byte-for-byte backup receipts for one-command `yolomac revert`, and optionally configures an **external APFS SSD + high-velocity agentic Rust build/cache pipeline**.

---

## Install

### Pre-built Universal Binary (Recommended — No Xcode CLT Required)

Download the signed, notarized universal (`arm64` + `x86_64`) tarball from GitHub Releases or install via Homebrew tap:

```bash
brew install fluffyrabbot/tap/yolomac
```

### Build From Source (macOS 14+, Swift 6+)

```bash
git clone https://github.com/fluffyrabbot/yolomac.git
cd yolomac
make install-local   # installs to ~/.local/bin/yolomac
```

---

## Quickstart

```bash
# 1. Read-only health check (changes nothing)
yolomac audit --profile agentic --rust

# 2. Preview exact actions in dry-run mode
yolomac apply --profile agentic --dry-run

# 3. Interactive one-time setup wizard (includes external-SSD Rust picker)
yolomac wizard

# 4. Inspect or undo saved changes anytime
yolomac receipts
yolomac revert --dry-run
yolomac revert           # or `yolomac revert --all`
```

---

## Subcommands

| Command | Purpose |
|---|---|
| `yolomac wizard` | Interactive one-time setup wizard (default when run with no args on a TTY) |
| `yolomac audit` | Read-only check (`--profile`, `--rust`, `--strict`, `--json`) |
| `yolomac apply` | Preview & apply rules (`--dry-run`, `--yes`, `--no-sudo`, `--no-shell-rc`, `--only`, `--skip`) |
| `yolomac revert` | Undo the latest active receipt (or `--all` / `--receipt <path>`) |
| `yolomac receipts` | List saved apply receipts and their active/reverted status |
| `yolomac list` | Tabulate all rules, profiles, and automation modes |
| `yolomac volumes` | Inspect mounted external drives for APFS qualification (rejects ExFAT/FAT32 & read-only drives) |
| `yolomac rust <status\|pause\|resume>` | Inspect Rust routing/`sccache` stats, or temporarily pause/resume external SSD `build-dir` when travelling |
| `yolomac ack [<rule-id>\|--clear]` | Acknowledge completed one-time manual GUI checks (`security.dev-tools`, `spotlight.privacy-guide`) |
| `yolomac open-panes [pane]` | Open verified System Settings panes (`spotlight --copy --reveal`, `devtools`, `local-network`, `fda`, `accessibility`, `automation`, `all`) |
| `yolomac unquarantine <path>...` | Recursively remove `com.apple.quarantine` from downloaded tools or fixtures |
| `yolomac awake -- <cmd>` | Run long builds or agent loops under `caffeinate -dims` in your foreground TTY |
| `yolomac completions <zsh\|bash\|fish>` | Print shell completion script |

---

## Tiered Profiles

| Profile | Included Scope |
|---|---|
| `standard` *(default)* | Apple-sanctioned developer defaults: Xcode CLT & Rosetta 2 checks, Spotlight `~/DevBuild.noindex` + Privacy guide, Developer Tools (`Privacy_DevTools`), `DevToolsSecurity` + `_developer` group, update-safe Touch ID `sudo` (auto-detects `pam_reattach.so` for `tmux`), Time Machine cache exclusions, iCloud workspace hazard audit, `.DS_Store` off on USB/network, `maxfiles` `65536/524288` LaunchDaemon + shell `ulimit`, CrashReporter dialogs off, Git macOS perf (`fsmonitor`, `untrackedCache`, `precomposeUnicode`, `manyFiles`). |
| `agentic` | Everything in `standard` + App Nap disabled on detected terminals/IDEs (Terminal, iTerm2, Ghostty, WezTerm, Alacritty, Kitty, Warp, Tabby, VS Code, Cursor, Windsurf, Zed, Xcode, JetBrains, Sublime, Antigravity, Claude, Codex), macOS 15/26 Local Network privacy pre-flight (`dns-sd`), TCC pre-flight panes, `HOMEBREW_CASK_OPTS="--no-quarantine"`, and `HOMEBREW_NO_AUTO_UPDATE=1`. |
| `yolo` | Everything in `agentic` + LaunchServices quarantine dialog off (`LSQuarantine=false`), AC-power idle sleep off (`pmset -c sleep 0 displaysleep 30`, battery untouched), and developer Finder/key-repeat QoL. *(Boot-volume Spotlight disable requires an additional explicit `--disable-boot-spotlight` opt-in.)* |

---

## Optional External-SSD & Agentic Rust Module

Protect your soldered Mac internal SSD and eliminate parallel-agent Cargo lock contention:

```bash
# Inspect mounted external drives (enforces writable APFS >= 10 GiB)
yolomac volumes

# Dry-run external APFS Rust setup with Cargo 1.91+ build.build-dir + sccache
yolomac apply --profile agentic --rust \
  --ext-volume /Volumes/DevSSD \
  --rust-cache sccache \
  --dry-run

# Or opt in to zero-copy APFS reflink/hardlink caching with kache
yolomac apply --profile agentic --rust \
  --ext-volume /Volumes/DevSSD \
  --rust-cache kache \
  --dry-run

# Unplugging your MacBook for travel? Pause & resume cleanly:
yolomac rust pause
yolomac rust resume
```

---

## Multi-Shell & Dotfile Compatibility

`yolomac` detects `$SHELL` (`zsh`, `bash`, or `fish`) and also checks your live environment and `~/.config/zsh/conf.d/*.zsh` / `~/.config/fish/conf.d/*.fish` during audits so custom dotfile managers don't produce false alerts. Pass `--no-shell-rc` if you manage shell rc files declaratively via Nix, Chezmoi, or GNU Stow.

---

## Documentation & Security

- [SECURITY.md](SECURITY.md) — Exact threat model, zero-telemetry guarantee, private `0700` staging, and complete list of `sudo` commands.
- [docs/SETTINGS-MATRIX.md](docs/SETTINGS-MATRIX.md) — Complete tabulated matrix of macOS 15/26 settings and deprecated myths avoided.
- [docs/RUST-CACHING-RESEARCH.md](docs/RUST-CACHING-RESEARCH.md) — 2026 comparative research on Cargo `build.build-dir`, `sccache`, `kache`, `zccache`, Cargo cache GC, and Apple Silicon linkers.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
