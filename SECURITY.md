# Security Model & Policy

`devmac` configures macOS developer settings transparently and conservatively. Because it invokes `sudo` for a small, explicit subset of system-level tweaks, its security boundaries are documented below.

## Guarantees

1. **Zero network access and zero telemetry:** `devmac` makes no outbound network requests and collects no analytics.
2. **Never weakens core macOS integrity boundaries:**
   - Never disables SIP (`csrutil`), AMFI, Gatekeeper (`spctl --global-disable`), or file quarantine (`LSQuarantine` / Homebrew `--no-quarantine`).
   - Never reads, writes, or tampers with `TCC.db` directly.
   - Never mutates Spotlight's internal `VolumeConfiguration.plist`.
   - Never writes to world-writable `/tmp` when staging root-owned files; temporary staging uses a user-private `0700` directory (`~/.config/devmac/tmp/`).
3. **Never runs as `sudo devmac`:** `devmac` refuses accidental root invocation (`SUDO_USER` set) so user dotfiles and preferences are never overwritten as root. Instead, it authenticates `sudo -v` once in the foreground TTY and uses `sudo -n` for individual system commands.
4. **Preview-first & reversible:**
   - Every mutating command supports `--dry-run`.
   - Before editing any user file (`~/.zshrc`, `~/.bash_profile`, `~/.config/fish/conf.d/devmac.fish`, `~/.config/devmac/env.*`, `~/.cargo/config.toml`, `/etc/pam.d/sudo_local`), `devmac` saves a byte-for-byte backup under `~/.config/devmac/backups/<receipt-id>/` and records exact pre-change values in `~/.config/devmac/receipts/<receipt-id>.json` for `devmac revert` / `devmac revert --all`.

## Complete List of `sudo` Operations

| Rule ID | Exact Privileged Operations |
|---|---|
| `security.dev-tools` | `sudo spctl developer-mode enable-terminal` |
| `security.devtools-security` | `sudo DevToolsSecurity -enable`, `sudo dseditgroup -o edit -a <user> -t user _developer` |
| `security.touchid-sudo` | `sudo install -m 0444 -o root -g wheel <private-tmp> /etc/pam.d/sudo_local` |
| `limits.maxfiles` | `sudo install -m 0644 -o root -g wheel <private-tmp> /Library/LaunchDaemons/dev.devmac.limit.maxfiles.plist`, `sudo launchctl bootout/bootstrap/limit maxfiles 65536 524288` |
| `power.ac-awake` *(`--always-on` module)* | `sudo pmset -c sleep 0 displaysleep 30` |
| `spotlight.global-disable` *(`--disable-boot-spotlight` module)* | `sudo mdutil -i off /` |
| `rust.ext-volume-prep` *(`--rust --ext-volume` module)* | `sudo mdutil -i off /Volumes/<ext>`, `sudo tmutil addexclusion -v /Volumes/<ext>` |

Pass `--no-sudo` to run only non-privileged user-level rules.

## Reporting Security Issues

Please open a private security advisory on the repository (or contact the maintainer directly) with reproduction steps before public disclosure.
