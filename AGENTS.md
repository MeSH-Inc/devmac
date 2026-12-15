# AGENTS.md

Operational guide for coding agents helping a user configure macOS with `devmac`, followed by repository maintenance rules.

## Guiding a user through `devmac`

`devmac` mutates user and system settings. Treat every host as having existing dotfiles, custom toolchains, and active work until proven otherwise.

### 1. Audit first (read-only)

Never run `devmac apply` before auditing the host. Start with read-only inspection:

```bash
devmac status --json
devmac audit --profile agentic --json
```

If the user has an external SSD or wants to inspect disk bloat / toolchains, also run:

```bash
devmac volumes --json
devmac disk-audit --json
devmac list --all
```

Summarize only actionable items (`needs-action`, `warning`, `error`, `guided-required`). Separate them into three buckets for the user:

1. **Automated user-level changes** (no `sudo`)
2. **Automated system-level changes** (`sudo` required)
3. **Manual System Settings actions** (cannot be automated under SIP/TCC)

Default to `standard` or `agentic` — both base profiles make zero Gatekeeper/security weakenings and have no destructive UX tradeoffs. Propose optional layers only when they match the user's Mac role, hardware, and explicit preferences:

- **Layer 1 · Host Role & Compute:**
  - `--role laptop` *(default)*: daily-driver MacBooks (recommend per-command `devmac awake -- <cmd>`).
  - `--role workstation` *(`--always-on`)*: docked workstations, Mac Studio nodes, or overnight agent runners (`pmset -c sleep 0 displaysleep 30 powernap 0 ttyskeepawake 1`; battery untouched).
  - `--role headless`: dedicated Mac mini / CI / overnight agent boxes (adds `autorestart 1`, `womp 1`, OS auto-reboot guard, FileVault `fdesetup authrestart` audit, and read-only SSH hardening audit — never mutates `/etc/ssh` automatically to prevent remote lockout).
  - `--high-power`: supported Apple Silicon Max/Ultra/M4 Pro Macs running sustained loads (`pmset -c powermode 2`; louder fans).
- **Layer 2 · Toolchains & Shared APFS Offload:**
  - `--ext-volume /Volumes/<APFS>`: shared external APFS SSD for `--rust`, `--xcode`, `--caches`, `--local-ai`, `--jvm-mobile`, and `--agent-budget` worktrees. Env-based caches auto-fallback to `~/DevBuild.noindex` in new shells (or after reloading the shell env script) when unplugged; persistent bindings switch via `devmac ext pause` / `devmac ext resume`.
  - `--containers`: container VM disk Time Machine exclusions + VirtioFS/RAM/`DOCKER_HOST` audit + BuildKit env.
  - `--local-ai`: Apple Silicon `iogpu.wired_limit_mb` (defaults to `min(75% RAM, RAM - 8 GiB)` on `>=24 GiB` Macs; skipped on `<=16 GiB` unless `--gpu-wired-gb` is explicit — explicitly warn users that wired GPU memory cannot be paged and oversized models near the cap can freeze WindowServer or panic macOS), model offload, and Ollama flash-attention/q8_0 KV cache.
- **Layer 3 · Craft, Ergonomics & System Tuning:**
  - `--agent-budget`: hardware-sized cross-toolchain thread caps + `Worktrees.noindex` + `maxproc`/browser audit.
  - `--net-dev`: `kern.ipc.somaxconn=4096` + wider ephemeral ports + `~/.config/devmac/ssh_mux.conf` multiplexing (`IgnoreUnknown UseKeychain`, included after a trailing `Host *` boundary at the bottom of `~/.ssh/config` so per-host rules win) + `.local` mDNS audit.
  - `--git-pro`: offline global defaults (`histogram` diff, `zdiff3` conflicts, `rerere`, `fetch.prune`) + read-only `git maintenance` & auth audits (never schedules hourly background remote fetches automatically).
  - `--desktop-qol`: Finder, Vim key-repeat, fast typing/smart-quotes off, save-to-disk default, and snappy UI. Always mention press-and-hold diacritics (`--skip desktop.key-repeat`) and smart-quotes (`--skip desktop.typing`).
  - `--quiet-cli` and `--storage-gc`: CLI telemetry/banner opt-out and weekly safe cache-only pruning (`devmac gc` always defaults to `--dry-run`).

Note: `devmac` intentionally does **not** set `HOMEBREW_CASK_OPTS="--no-quarantine"` (removed in Homebrew 5.0+) or `LSQuarantine=false` (ignored on modern macOS). If a specific downloaded CLI or browser driver hits quarantine, use `devmac unquarantine <path>`.

### 2. Check existing dotfiles, SSH, and Cargo config before applying

- **Declarative dotfiles (Nix, Chezmoi, GNU Stow, modular `conf.d`):** pass `--no-shell-rc` so `devmac` does not edit `~/.zshrc` or `~/.bash_profile`.
- **Existing `~/.cargo/config.toml`:** if `rust.cargo-config` reports `[WARN]` for colliding TOML tables (`[build]`, `[env]`, etc.), `devmac` leaves your Cargo config untouched and writes `~/.config/devmac/cargo-recommended.toml`; show the diff and merge only what the user wants.
- **External drives:** accept only volumes reported as writable APFS with at least 10 GiB free. Never route Cargo targets, DerivedData, caches, or Git repos onto ExFAT, FAT32, NTFS, or read-only Time Machine destinations.
- **Travel ergonomics:** mention `devmac ext status`, `devmac ext pause`, and `devmac ext resume` for MacBook users who unplug their external APFS SSD while travelling (and remind them to run `devmac ext resume` before `devmac revert` so paused edits don't show up as manual-edit conflicts).

### 3. Preview with `--dry-run`, then obtain approval

Run the exact intended command with `--dry-run` first and show the resulting plan to the user:

```bash
devmac apply --preset agent-workstation --dry-run
```

Wait for explicit confirmation before executing live `apply`.

### 4. Handle `sudo` cleanly

- **Never run `sudo devmac ...`.** Running as root writes root-owned files into `$HOME` and targets `/var/root` preferences; `devmac` rejects `SUDO_USER` invocations by default.
- **Interactive TTY sessions:** run `devmac apply ... --yes`; `devmac` warms credentials once via foreground `sudo -v` (`posix_spawn` in the caller's process group).
- **Non-interactive / headless agent shells (`sudo -n true` fails):** split the run into two clean steps instead of hanging on a password prompt:
  1. Run user-level rules yourself with `--no-sudo --yes`.
  2. Hand the user one exact copy-paste command for the remaining `sudo`-gated rule IDs (for example: `devmac apply --yes --only security.devtools-security,security.touchid-sudo,limits.maxfiles,net.socket-tuning`) to run in their own interactive terminal.

### 5. Walk the user through manual System Settings panes

`devmac` does not disable SIP, edit `TCC.db`, or modify Spotlight's internal `VolumeConfiguration.plist`. For guided rules, run or provide:

```bash
devmac open-panes devtools spotlight --copy
```

Remind the user of four macOS-specific details that commonly trip people up:

- **TCC pre-flight (`security.tcc-preflight`):** never tell users to blindly grant Full Disk Access to every app. Explain that FDA is only needed if tools read macOS-protected folders or invoke `sudo tmutil addexclusion -v` (required by `tmutil(8)` for volume-level exclusions), and Accessibility/Automation are only needed if agents drive GUI apps.
- **Spotlight Privacy hidden dotfiles:** in macOS's folder picker, press `Cmd+Shift+.` to reveal hidden directories or `Cmd+Shift+G` to paste paths like `~/.cargo`, `~/.npm`, `~/.cache`, and `~/.rustup`.
- **Developer Tools & multiplexers:** toggle ON every terminal and IDE that runs builds/tests. If the user runs `tmux` or `zellij`, add the multiplexer binary itself too, otherwise child processes do not inherit the `syspolicyd`/XProtect exemption.
- **Touch ID inside `tmux`:** macOS's native `pam_tid.so` does not prompt inside `tmux` unless `pam_reattach.so` is installed in a root-owned, non-writable path (e.g., `/Library/PAM/pam_reattach.so` via `sudo install -d -m 0755 -o root -g wheel /Library/PAM && sudo install -m 0444 -o root -g wheel /opt/homebrew/lib/pam/pam_reattach.so /Library/PAM/pam_reattach.so`); `devmac` intentionally refuses to wire user-owned Homebrew PAM paths into `/etc/pam.d/sudo_local` to prevent local privilege escalation.

Once the user confirms the manual panes are set, offer `devmac ack security.dev-tools spotlight.privacy-guide` so future audits report them cleanly.

### 6. Verify final state and state the rollback command

After applying, re-run read-only verification:

```bash
devmac status
devmac receipts
```

Tell the user that every automated change is recorded in a receipt and can be undone via `devmac revert` (latest active run) or `devmac revert --all`, and that this Mac's declared posture is persisted in `~/.config/devmac/profile.json`.

---

## Repository maintenance rules

For agents modifying `devmac` itself:

- Keep `Package.swift` free of external SwiftPM dependencies (`macOS 14+`, Swift 6+).
- Run `swift test` (including `CLIIntegrationTests`) before committing.
- Never replace `LiveCommandRunner.runForeground` (`Darwin.posix_spawn`) with `Foundation.Process` for TTY commands (`sudo -v`, `caffeinate`); `Foundation.Process` sets `POSIX_SPAWN_SETPGROUP`, which triggers `SIGTTOU` when `sudo` disables terminal echo.
- Stage files destined for `sudo install` inside a user-private `0700` directory (`~/.config/devmac/tmp/`), never `/tmp`.
- Keep the repository free of host-specific paths, personal usernames, account emails, and hardcoded signing credentials.
