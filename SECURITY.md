# Security Model & Policy

`devmac` configures macOS developer settings transparently and conservatively. Because it invokes `sudo` for a small, explicit subset of system-level tweaks, its security boundaries and fail-safe guards are documented below.

## Guarantees

1. **No outbound telemetry or remote API calls:** `devmac` itself collects no analytics and never contacts external servers (all `go env` probes explicitly pin `GOTOOLCHAIN=local` so Go never triggers automatic toolchain downloads). *(Note: `security.local-network` runs a 1.5s local Bonjour `dns-sd -B _ssh._tcp local` probe on the LAN to surface macOS's Local Network privacy dialog; `git.maintenance` is read-only audit-only so `devmac` never schedules background remote Git fetches automatically.)*
2. **Never weakens core macOS integrity boundaries:**
   - Never disables SIP (`csrutil`), AMFI, FileVault, Gatekeeper (`spctl --global-disable`), or file quarantine (`LSQuarantine` / Homebrew `--no-quarantine`).
   - Never reads, writes, or tampers with `TCC.db` directly.
   - Never mutates Spotlight's internal `VolumeConfiguration.plist`.
   - Never writes to world-writable `/tmp` when staging root-owned files; temporary staging uses a user-private `0700` directory (`~/.config/devmac/tmp/`).
3. **Fail-safe guards on sharp system rules:**
   - **`headless.ssh-hardening` (audit-only):** Never modifies `/etc/ssh/sshd_config` or `/etc/ssh/sshd_config.d/`. Audits Remote Login, validates `~/.ssh/authorized_keys` via `/usr/bin/ssh-keygen -lf`, inspects effective `sshd -T`, and directs users to confirm client private-key possession and test key-only login in a second terminal before manually disabling password authentication.
   - **`security.dev-tools`:** Calls `sudo spctl developer-mode enable-terminal`, which is a one-way macOS TCC registration (not undone by `devmac revert`; toggle off in System Settings > Privacy & Security > Developer Tools if undesired).
   - **`security.touchid-sudo`:** Writes update-safe `/etc/pam.d/sudo_local` (`pam_tid.so`). Only wires `pam_reattach.so` into root PAM when the resolved binary and every ancestor directory are root-owned (`uid 0`) and not group/world-writable (e.g. `/Library/PAM/pam_reattach.so`) — refuses user-owned Homebrew paths (`/opt/homebrew/lib/pam/pam_reattach.so`) to prevent local root-escalation, and flags missing or user-writable PAM module references as warnings during `audit`.
   - **`local-ai.gpu-wired-limit`:** Refuses to raise `iogpu.wired_limit_mb` on Intel Macs or `<=16 GiB` Macs by default, defaults to `min(75% RAM, RAM - 8 GiB)` on `>=24 GiB` Apple Silicon, enforces a hard `RAM - 6 GiB` ceiling even with `--gpu-wired-gb`, and cross-checks combined host RAM reservations across GPU wired limits, Docker/Colima/Podman static VM RAM, and Gradle `-Xmx` heap. Wired GPU memory cannot be paged or compressed; pushing an oversized model near the cap can freeze WindowServer or panic macOS.
   - **`rust.cargo-config`:** Never strips or overwrites conflicting user TOML tables in `~/.cargo/config.toml`; on any table/inline-table collision, leaves your Cargo config untouched and writes a non-destructive snippet to `~/.config/devmac/cargo-recommended.toml` for manual merge.
   - **`net.ssh-mux`:** Writes `~/.config/devmac/ssh_mux.conf` (`0600`) with `ControlPath ~/.ssh/cm-%C` (falling back to `~/.ssh/%C` or warning when `$HOME` would exceed macOS's 104-byte Unix domain socket `sun_path` limit) and `IgnoreUnknown UseKeychain` (scanning both `~/.ssh/config` and recursively `Include`d files so `UseKeychain` is omitted when an earlier `IgnoreUnknown` would break non-Apple OpenSSH), audits `0700` on `~/.ssh` and `0600` on `~/.ssh/config`, and ensures the trailing `Host *` boundary + `Include` stays at the **bottom** of `~/.ssh/config` so explicit per-host rules above it always take precedence (and is immune to an early user `Include config.d/*`).
   - **`devmac gc` / `storage.gc-agent`:** Bare `devmac gc` always defaults to `--dry-run`; default and scheduled weekly runs source managed `~/.config/devmac/env.{zsh,sh}` (respecting offloaded `UV_CACHE_DIR`), skip pruning while active `uv`/`pnpm`/`brew` processes are running, rotate `gc.log` at 1 MiB, and never delete Homebrew formula versions, simulator devices, or user source files unless `--include-extended` is explicitly passed on demand.
   - **`devmac unquarantine`:** Refuses recursive quarantine stripping on broad system, user, and volume roots (`/`, `/Applications`, `~`, `~/Downloads`, `/Volumes/<Name>`, etc.), inspects macOS code signatures (`codesign -dv` / `--verify`), and requires explicit interactive confirmation or `--yes` for unsigned, ad-hoc, or invalidly signed binaries.
   - **Concurrency, MDM & live-app guards:** Live mutating commands acquire an advisory `flock(2)` lock at `~/.config/devmac/.devmac.lock` so concurrent coding agents cannot race on receipts or configs. `defaults`-mutating rules detect MDM-enforced keys (`CFPreferencesAppValueIsForced`) instead of recording ineffective overrides, and surface restart warnings when Xcode, Finder, Dock, terminals/IDEs, local AI apps, or active build processes are running.
   - **Manifest separation:** `~/.config/devmac/profile.json` stores durable host posture independently of rollback receipts.
4. **Never runs as `sudo devmac`:** `devmac` refuses accidental root invocation (`SUDO_USER` set) so user dotfiles and preferences are never overwritten as root. Instead, it authenticates `sudo -v` once in the foreground TTY and uses `sudo -n` for individual system commands.
5. **Preview-first & reversible:**
   - Every mutating command supports `--dry-run`.
   - Before editing any user or system file (`~/.zshrc`, `~/.bash_profile`, `~/.profile`, `~/.config/fish/conf.d/devmac.fish`, `~/.config/devmac/env.*`, `~/.cargo/config.toml` / `$CARGO_HOME/config`, `~/.ssh/config`, `~/.config/devmac/ssh_mux.conf`, `~/.gradle/gradle.properties`, `~/Library/LaunchAgents/dev.devmac.*.plist`, `/etc/pam.d/sudo_local`, `/etc/ssh/sshd_config.d/100-devmac.conf`, `/Library/LaunchDaemons/dev.devmac.*.plist`), `devmac` saves a byte-for-byte backup with SHA-256 integrity hash under `~/.config/devmac/backups/<receipt-id>/`, records a post-apply SHA-256 fingerprint (so `devmac revert` never silently clobbers post-apply manual edits on user files, LaunchAgents, LaunchDaemons, or privileged system files), preserves dotfile symlinks (GNU Stow/Chezmoi/Home-Manager), and incrementally checkpoints receipts in `~/.config/devmac/receipts/<receipt-id>.json` after every mutating step and revert step.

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
| `ext.volume-prep` | `--ext-volume` | `sudo mdutil -i off /Volumes/<ext>`, `sudo tmutil addexclusion -v /Volumes/<ext>` *(requires Full Disk Access)* |
| `local-ai.gpu-wired-limit` | `--local-ai` | `sudo install -m 0644 -o root -g wheel <private-tmp> /Library/LaunchDaemons/dev.devmac.sysctl.iogpu.plist`, `sudo launchctl bootout/bootstrap system/...`, `sudo sysctl -w iogpu.wired_limit_mb=<MiB>` |
| `net.socket-tuning` | `--net-dev` | `sudo install -m 0644 -o root -g wheel <private-tmp> /Library/LaunchDaemons/dev.devmac.sysctl.net.plist`, `sudo launchctl bootout/bootstrap system/...`, `sudo sysctl -w kern.ipc.somaxconn=4096 net.inet.ip.portrange.first=32768` |

Pass `--no-sudo` to run only non-privileged user-level rules.

## Reporting Security Issues

Please open a private security advisory on the repository (or contact the maintainer directly) with reproduction steps before public disclosure.
