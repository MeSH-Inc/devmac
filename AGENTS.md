# AGENTS.md

Operational guide for coding agents helping a user configure macOS with `yolomac`, followed by repository maintenance rules.

## Guiding a user through `yolomac`

`yolomac` mutates user and system settings. Treat every host as having existing dotfiles, custom toolchains, and active work until proven otherwise.

### 1. Audit first (read-only)

Never run `yolomac apply` before auditing the host. Start with read-only JSON or text inspection:

```bash
yolomac audit --profile agentic --json
```

If the user builds Rust or wants to move build artifacts off the internal SSD, also run:

```bash
yolomac audit --profile agentic --rust --json
yolomac volumes --json
yolomac rust status --json
```

Summarize only actionable items (`needs-action`, `warning`, `error`, `guided-required`). Separate them into three buckets for the user:

1. **Automated user-level changes** (no `sudo`)
2. **Automated system-level changes** (`sudo` required)
3. **Manual System Settings actions** (cannot be automated under SIP/TCC)

Default to `standard` or `agentic` — both profiles make zero Gatekeeper/security weakenings and have no destructive UX tradeoffs. Only propose orthogonal opt-in modules when they match the user's host role and explicit preferences:

- `--rust` (+ `--ext-volume /Volumes/<APFS>`): Rust developers or multi-worktree setups offloading build artifacts/caches.
- `--always-on` (`power.ac-awake`): docked workstations, Mac mini/Studio nodes, or overnight agent runners. For daily-driver laptops, recommend per-command `yolomac awake -- <cmd>` instead of global AC `pmset` changes.
- `--desktop-qol` (`desktop.finder`, `desktop.key-repeat`): personal keyboard/Vim-first Macs. Always mention that `desktop.key-repeat` disables macOS press-and-hold diacritics (`é`/`ñ`) and can be excluded with `--skip desktop.key-repeat`.
- `--disable-boot-spotlight` (`spotlight.global-disable`): **only** headless/SSH-only CI or build boxes (or users who explicitly ask for it knowing it breaks Cmd+Space app launch, Finder, Mail, and System Settings search).

Note: `yolomac` intentionally does **not** set `HOMEBREW_CASK_OPTS="--no-quarantine"` (removed in Homebrew 5.0+) or `LSQuarantine=false` (ignored on modern macOS). If a specific downloaded CLI or browser driver hits quarantine, use `yolomac unquarantine <path>`.

### 2. Check existing dotfiles and Cargo config before applying

- **Declarative dotfiles (Nix, Chezmoi, GNU Stow, modular `conf.d`):** pass `--no-shell-rc` so `yolomac` does not edit `~/.zshrc` or `~/.bash_profile`.
- **Existing `~/.cargo/config.toml`:** if `rust.cargo-config` reports `[WARN]` for colliding TOML tables (`[build]`, `[env]`, etc.), do **not** pass `--force-cargo-merge` without explicit approval. Let `yolomac` write `~/.config/yolomac/cargo-recommended.toml`, then show the diff and merge only what the user wants.
- **External drives:** accept only volumes reported as writable APFS with at least 10 GiB free. Never route Cargo targets or Git repos onto ExFAT, FAT32, NTFS, or read-only Time Machine destinations.
- **Rust routing & cache defaults:**
  - Prefer `--rust-routing auto` (uses native Cargo 1.91+ `build.build-dir = "<ext>/yolomac-build.noindex/{workspace-path-hash}"` with zero cross-worktree lock contention; falls back to a per-workspace wrapper on older Cargo).
  - Default cache backend is `sccache` (mature, Homebrew-bottled, covers Rust and C/C++ `-sys` crates). Offer `kache` when the user runs many parallel `git worktrees` on APFS and wants zero-copy reflink deduplication.
  - Mention `yolomac rust pause` and `yolomac rust resume` for MacBook users who unplug their external SSD while travelling.

### 3. Preview with `--dry-run`, then obtain approval

Run the exact intended command with `--dry-run` first and show the resulting plan to the user:

```bash
yolomac apply --profile agentic --dry-run
```

Wait for explicit confirmation before executing live `apply`.

### 4. Handle `sudo` cleanly

- **Never run `sudo yolomac ...`.** Running as root writes root-owned files into `$HOME` and targets `/var/root` preferences; `yolomac` rejects `SUDO_USER` invocations by default.
- **Interactive TTY sessions:** run `yolomac apply ... --yes`; `yolomac` warms credentials once via foreground `sudo -v` (`posix_spawn` in the caller's process group).
- **Non-interactive / headless agent shells (`sudo -n true` fails):** split the run into two clean steps instead of hanging on a password prompt:
  1. Run user-level rules yourself with `--no-sudo --yes`.
  2. Hand the user one exact copy-paste command for the remaining `sudo`-gated rule IDs (for example: `yolomac apply --yes --only security.devtools-security,security.touchid-sudo,limits.maxfiles`) to run in their own interactive terminal.

### 5. Walk the user through manual System Settings panes

`yolomac` does not disable SIP, edit `TCC.db`, or modify Spotlight's internal `VolumeConfiguration.plist`. For guided rules, run or provide:

```bash
yolomac open-panes devtools spotlight --copy
```

Remind the user of three macOS-specific details that commonly trip people up:

- **TCC pre-flight (`security.tcc-preflight`):** never tell users to blindly grant Full Disk Access to every app. Explain that FDA is only needed if tools read macOS-protected folders, and Accessibility/Automation are only needed if agents drive GUI apps.
- **Spotlight Privacy hidden dotfiles:** in macOS's folder picker, press `Cmd+Shift+.` to reveal hidden directories or `Cmd+Shift+G` to paste paths like `~/.cargo`, `~/.npm`, `~/.cache`, and `~/.rustup`.
- **Developer Tools & multiplexers:** toggle ON every terminal and IDE that runs builds/tests. If the user runs `tmux` or `zellij`, add the multiplexer binary itself too, otherwise child processes do not inherit the `syspolicyd`/XProtect exemption.
- **Touch ID inside `tmux`:** macOS's native `pam_tid.so` does not prompt inside `tmux` unless `pam-reattach` (`brew install pam-reattach`) is installed.

Once the user confirms the manual panes are set, offer `yolomac ack security.dev-tools spotlight.privacy-guide` so future audits report them cleanly.

### 6. Verify final state and state the rollback command

After applying, re-run read-only verification:

```bash
yolomac audit --profile agentic
yolomac receipts
```

Tell the user that every automated change is recorded in a receipt and can be undone via `yolomac revert` (latest active run) or `yolomac revert --all`.

---

## Repository maintenance rules

For agents modifying `yolomac` itself:

- Keep `Package.swift` free of external SwiftPM dependencies (`macOS 14+`, Swift 6+).
- Run `swift test` (including `CLIIntegrationTests`) before committing.
- Never replace `LiveCommandRunner.runForeground` (`Darwin.posix_spawn`) with `Foundation.Process` for TTY commands (`sudo -v`, `caffeinate`); `Foundation.Process` sets `POSIX_SPAWN_SETPGROUP`, which triggers `SIGTTOU` when `sudo` disables terminal echo.
- Stage files destined for `sudo install` inside a user-private `0700` directory (`~/.config/yolomac/tmp/`), never `/tmp`.
- Keep the repository free of host-specific paths, personal usernames, account emails, and hardcoded signing credentials.
