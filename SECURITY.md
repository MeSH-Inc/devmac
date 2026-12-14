# Security Model & Policy

`devmac` configures macOS developer settings transparently and conservatively. Because it invokes `sudo` for a small, explicit subset of system-level tweaks, its security boundaries and fail-safe guards are documented below.

## Guarantees

1. **Zero network access and zero telemetry:** `devmac` itself makes no outbound network requests and collects no analytics. *(Note: opting into Layer 3 `--git-pro` enables Git's native background `git maintenance`, whose prefetch task periodically fetches remote Git objects on schedule.)*
2. **Never weakens core macOS integrity boundaries:**
   - Never disables SIP (`csrutil`), AMFI, FileVault, Gatekeeper (`spctl --global-disable`), or file quarantine (`LSQuarantine` / Homebrew `--no-quarantine`).
   - Never reads, writes, or tampers with `TCC.db` directly.
   - Never mutates Spotlight's internal `VolumeConfiguration.plist`.
   - Never writes to world-writable `/tmp` when staging root-owned files; temporary staging uses a user-private `0700` directory (`~/.config/devmac/tmp/`).
3. **Fail-safe guards on sharp system rules:**
   - **`headless.ssh-hardening`:** Only installs `/etc/ssh/sshd_config.d/100-devmac.conf` if Remote Login (`sshd`) is active **and** `~/.ssh/authorized_keys` passes `/usr/bin/ssh-keygen -lf` validation, and checks effective `sshd -T` config so shadowing is surfaced immediately.
   - **`local-ai.gpu-wired-limit`:** Refuses to raise `iogpu.wired_limit_mb` on Intel Macs or `<=16 GiB` Macs by default, defaults to `min(75% RAM, RAM - 8 GiB)` on `>=24 GiB` Apple Silicon, and enforces a hard `RAM - 6 GiB` ceiling even with `--gpu-wired-gb` so macOS WindowServer never starves.
   - **`net.ssh-mux`:** Enforces `0700` on `~/.ssh` / `~/.ssh/config.d` and `0600` on `~/.ssh/config` / `devmac.conf`, and appends a trailing `Host *` boundary + `Include` at the **bottom** of `~/.ssh/config` so explicit per-host rules above it always take precedence while unrelated hosts still match.
   - **`devmac gc` / `storage.gc-agent`:** Bare `devmac gc` always defaults to `--dry-run`; default and scheduled weekly runs prune strictly disposable caches (`uv cache prune`, `pnpm store prune`, `cargo-sweep --time 14 ~/DevBuild.noindex`) and never delete Homebrew formula versions, simulator devices, or user source files unless `--include-extended` is explicitly passed on demand.
   - **Manifest separation:** `~/.config/devmac/profile.json` stores durable host posture independently of rollback receipts and never persists one-time dangerous authorizations (`--disable-boot-spotlight` or `--force-cargo-merge`).
4. **Never runs as `sudo devmac`:** `devmac` refuses accidental root invocation (`SUDO_USER` set) so user dotfiles and preferences are never overwritten as root. Instead, it authenticates `sudo -v` once in the foreground TTY and uses `sudo -n` for individual system commands.
5. **Preview-first & reversible:**
   - Every mutating command supports `--dry-run`.
   - Before editing any user or system file (`~/.zshrc`, `~/.bash_profile`, `~/.config/fish/conf.d/devmac.fish`, `~/.config/devmac/env.*`, `~/.cargo/config.toml`, `~/.ssh/config`, `~/.gradle/gradle.properties`, `/etc/pam.d/sudo_local`, `/etc/ssh/sshd_config.d/100-devmac.conf`), `devmac` saves a byte-for-byte backup under `~/.config/devmac/backups/<receipt-id>/` and records exact pre-change values in `~/.config/devmac/receipts/<receipt-id>.json` for `devmac revert` / `devmac revert --all`.

## Complete List of `sudo` Operations

| Rule ID | Scope | Exact Privileged Operations |
|---|---|---|
| `security.dev-tools` | `standard` | `sudo spctl developer-mode enable-terminal` |
| `security.devtools-security` | `standard` | `sudo DevToolsSecurity -enable`, `sudo dseditgroup -o edit -a <user> -t user _developer` |
| `security.touchid-sudo` | `standard` | `sudo install -m 0444 -o root -g wheel <private-tmp> /etc/pam.d/sudo_local` |
| `limits.maxfiles` | `standard` | `sudo install -m 0644 -o root -g wheel <private-tmp> /Library/LaunchDaemons/dev.devmac.limit.maxfiles.plist`, `sudo launchctl bootout/bootstrap/limit maxfiles 65536 524288` |
| `power.ac-awake` | `--role workstation` | `sudo pmset -c sleep 0 displaysleep 30 powernap 0 ttyskeepawake 1` |
| `power.high-power` | `--high-power` | `sudo pmset -c powermode 2` |
| `headless.power-resilience` | `--role headless` | `sudo pmset -c autorestart 1 womp 1` |
| `headless.update-guard` | `--role headless` | `sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false` |
| `headless.ssh-hardening` | `--role headless` | `sudo install -m 0644 -o root -g wheel <private-tmp> /etc/ssh/sshd_config.d/100-devmac.conf` |
| `spotlight.global-disable` | `--disable-boot-spotlight` | `sudo mdutil -i off /` |
| `ext.volume-prep` | `--ext-volume` | `sudo mdutil -i off /Volumes/<ext>`, `sudo tmutil addexclusion -v /Volumes/<ext>` *(requires Full Disk Access)* |
| `local-ai.gpu-wired-limit` | `--local-ai` | `sudo install -m 0644 -o root -g wheel <private-tmp> /Library/LaunchDaemons/dev.devmac.sysctl.iogpu.plist`, `sudo launchctl bootout/bootstrap system/...`, `sudo sysctl -w iogpu.wired_limit_mb=<MiB>` |
| `net.socket-tuning` | `--net-dev` | `sudo install -m 0644 -o root -g wheel <private-tmp> /Library/LaunchDaemons/dev.devmac.sysctl.net.plist`, `sudo launchctl bootout/bootstrap system/...`, `sudo sysctl -w kern.ipc.somaxconn=4096 net.inet.ip.portrange.first=32768` |

Pass `--no-sudo` to run only non-privileged user-level rules.

## Reporting Security Issues

Please open a private security advisory on the repository (or contact the maintainer directly) with reproduction steps before public disclosure.
