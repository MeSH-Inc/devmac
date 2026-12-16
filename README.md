# devmac

macOS CLI that audits, applies, and reverts developer, workstation, and coding-agent settings (macOS 14 Sonoma, 15 Sequoia, and 26 Tahoe).

Default macOS settings index build directories with Spotlight (`mds_stores`), scan every newly compiled test binary with XProtect, cap `launchd` soft file descriptors at `256`, cap localhost socket backlogs at `128`, pin deleted `target/` and `DerivedData/` trees in hourly Time Machine snapshots, throttle backgrounded terminals via App Nap, and drop local-network traffic from CLI tools.

`devmac` fixes these with **2 safe base profiles** (`standard`, `agentic`), **3 orthogonal optional layers**, `--dry-run` previews, declarative host manifests (`~/.config/devmac/profile.json`), and SHA-256-verified backups for `devmac revert`. It makes zero network calls, collects no telemetry, and never disables SIP, Gatekeeper, FileVault, or global quarantine.

## Install

Pre-built universal (`arm64` + `x86_64`), Developer ID signed, Apple-notarized binary (no Xcode CLT required):

```bash
brew install MeSH-Inc/tap/devmac
```

Or build from source (macOS 14+, Swift 6+, zero external dependencies):

```bash
git clone https://github.com/MeSH-Inc/devmac.git && cd devmac && make install-local
```

## Quickstart

### Option 1: Let your AI coding agent guide you

Paste this into Claude Code, Codex, Cursor, Antigravity, or any coding agent:

> Install `devmac` (`brew install MeSH-Inc/tap/devmac`), run `devmac guide`, and walk me through configuring this Mac.

`devmac guide` ships the agent interview & execution protocol directly inside the binary (also available as an Agent Skill at [skills/devmac/SKILL.md](skills/devmac/SKILL.md)), and `devmac discover --json` gives the agent a fast `<1s` read-only snapshot of your hardware, toolchains, external APFS SSDs, dotfiles, and `sudo` state.

### Option 2: Run interactively in your terminal

```bash
devmac wizard          # 4-step auto-detect setup wizard (saves ~/.config/devmac/profile.json)
devmac status          # One-screen posture, drift, external SSD & RAM budget dashboard
devmac audit           # Actionable-only drift check (-v for all, --json for scripts)
devmac revert          # Undo latest active run (--dry-run to preview, --all for everything)
```

## Architecture: 2 Base Profiles + 3 Optional Layers

Base profiles make zero security weakenings and zero lifestyle breakages. Settings with hardware, toolchain, or personal-UX tradeoffs are opt-in:

| Layer | Flags | What it configures |
|---|---|---|
| **Base** | `--profile standard` *(default)* | CLT/Rosetta checks, `~/DevBuild.noindex` + Spotlight guide, Developer Tools & `DevToolsSecurity`, update-safe Touch ID `sudo`, Firewall & iCloud audits, Time Machine cache exclusions, `.DS_Store` off on USB/net, `maxfiles` `65536/524288`, CrashReporter off, Git macOS perf. |
| **Base** | `--profile agentic` | `standard` + App Nap off on detected terminals/IDEs, Local Network & scoped TCC guides, quiet Homebrew agent env. |
| **Layer 1 · Role** | `--role laptop\|workstation\|headless`, `--high-power` | AC awake policy (`--always-on`), headless auto-restart/WoL/OS-reboot guard + read-only FileVault & SSH audits, AC High Power Mode. |
| **Layer 2 · Offload & SDKs** | `--ext-volume /Volumes/<APFS>`, `--rust`, `--xcode`, `--caches`, `--containers`, `--local-ai`, `--jvm-mobile` | Shared external APFS `.noindex` offload (auto-fallback for shell caches; `devmac ext pause\|resume` for persistent bindings), Cargo 1.91+ `build-dir` + `sccache`/`kache`/`zccache`, Xcode `DerivedData` + compile caps, Go/uv/pip/npm/bun/Playwright/Homebrew caches, VM TM exclusions + RAM audit, Apple Silicon `iogpu.wired_limit_mb` (with cross-module RAM budget guard) + model offload, Gradle/Android/Flutter tuning. |
| **Layer 3 · Craft & Tuning** | `--agent-budget`, `--net-dev`, `--git-pro`, `--desktop-qol`, `--quiet-cli`, `--storage-gc` | Cross-toolchain thread caps + `Worktrees.noindex`, localhost socket tuning + `sun_path`-safe SSH multiplexing, Git workflow defaults, 5 skippable Finder/typing/Dock QoL rules, CLI telemetry opt-outs, weekly `lockf`-serialized disposable cache GC. |
| **Presets** | `--preset laptop\|agent-workstation\|ci-mini\|ai-studio` | Transparent combinations of profile + role + modules (expanded explicitly in `--dry-run` and `profile.json`). |

Run `devmac list --all` (or see [docs/SETTINGS-MATRIX.md](docs/SETTINGS-MATRIX.md)) for the full 58-rule catalog and exact tradeoffs.

## Subcommands

| Command | Purpose |
|---|---|
| `devmac wizard` | Auto-detect-first 4-step interactive setup wizard (TTY default) |
| `devmac guide` | Print the embedded AI-agent interview & execution playbook (also `help --agent`) |
| `devmac discover` | Fast `<1s` read-only host, toolchain, APFS volume, dotfile & `sudo` probe (`--json`) |
| `devmac status` / `audit` | Drift, external APFS offload, disk headroom & cross-module RAM budget checks |
| `devmac apply` / `revert` / `receipts` | Preview (`--dry-run`), apply (`--no-sudo`, `--no-shell-rc`, `--only`, `--skip`), and safely undo runs |
| `devmac list` / `volumes` / `rust` | Inspect rules (`--all`), external APFS qualification, and Cargo/sccache routing |
| `devmac ext <status\|pause\|resume>` | Pause/resume persistent external APFS bindings with UUID checks when unplugging |
| `devmac disk-audit` / `gc` | Read-only cache/snapshot breakdown and safe disposable pruning (defaults to `--dry-run`) |
| `devmac ack` / `open-panes` | Open macOS System Settings panes (`--copy`/`--reveal`) and acknowledge manual checks |
| `devmac unquarantine <path>...` | Strip `com.apple.quarantine` from specific trusted targets (Apple/Developer ID trust, archive, symlink & broad-path guards) |
| `devmac awake -- <cmd>` / `completions` | Run under `caffeinate -dims` in foreground TTY / generate `zsh`, `bash`, `fish` completions |

## Documentation

- [skills/devmac/SKILL.md](skills/devmac/SKILL.md) — Portable Agent Skill (mirrors `devmac guide`).
- [AGENTS.md](AGENTS.md) — Repository agent pointer & Swift contributor rules.
- [SECURITY.md](SECURITY.md) — Threat model, private `0700` staging, fail-safe guards, and full `sudo` table.
- [docs/SETTINGS-MATRIX.md](docs/SETTINGS-MATRIX.md) — Complete 58-rule matrix and deprecated macOS myths avoided.
- [docs/RUST-CACHING-RESEARCH.md](docs/RUST-CACHING-RESEARCH.md) — Cargo `build-dir`, `sccache`/`kache`/`zccache`, and Apple Silicon linker notes.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
