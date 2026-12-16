import Foundation

/// Canonical end-user agent playbook embedded directly in the `devmac` binary (`devmac guide` / `devmac help --agent`)
/// and mirrored in `skills/devmac/SKILL.md` (verified in sync by unit tests).
public enum AgentGuide {
    public static let markdown: String = """
    # Guiding a macOS developer through `devmac`

    You are helping a Mac owner choose and safely apply developer settings with `devmac`.
    - **Never run `devmac wizard`** — it requires a TTY; you are the interactive guide.
    - **Never run `devmac disk-audit` upfront** — recursive `du` over large caches can stall for 30–90s; run only if the user asks about disk bloat.
    - **Never run `sudo devmac ...`** — running as root writes root-owned files into `$HOME` and is rejected by default.

    ## 1. Discover first (fast, read-only)

    Run one command before asking any questions:

    ```bash
    devmac discover --json
    ```

    Inspect `hardware`, `bootVolumeFreeGiB`, `memoryBudget`, `detectedToolchains`, `qualifiedExternalVolumes`, `shell` (including `declarativeDotfileHints` and `zshrcEarlyReturnLine`), `sudoCached`, `existingConfigs`, `savedManifest`, and `actionableAuditItems`. For the full 58-rule catalog run `devmac list --all --json` only if needed.

    ## 2. Interview in plain English (ask only what applies)

    Summarize what you detected in 2–3 lines, then ask 3–5 concrete questions without dumping CLI flags:

    1. **Posture & host role:** Conservative baseline (`standard`) or coding-agent daily driver (`agentic`)? Carried laptop (`laptop`, battery untouched), docked desk/overnight (`workstation`), or dedicated mini/CI (`headless`)? Only offer `--high-power` if `hardware.supportsHighPowerMode` is `true` (louder fans).
    2. **Detected stacks & external SSD:** Confirm only the toolchains present in `detectedToolchains` (`--rust`, `--xcode`, `--caches`, `--containers`, `--jvm-mobile`, plus `--local-ai` only on Apple Silicon with `>=24 GiB` RAM — warn that wired GPU memory is non-pageable and oversized models near the cap can freeze WindowServer or panic macOS). Offer `--ext-volume <mount>` only if `qualifiedExternalVolumes` is non-empty (never route onto ExFAT/FAT32/NTFS; remind MacBook users about `devmac ext pause` / `devmac ext resume` before unplugging).
    3. **Opinionated personal opt-ins (never assume):** Ask plainly with tradeoffs before enabling `--desktop-qol` (note press-and-hold accents via `desktop.key-repeat` and smart quotes via `desktop.typing`, independently skippable with `--skip`), `--git-pro`, `--net-dev`, `--agent-budget`, `--quiet-cli`, or `--storage-gc`.
    4. **Dotfiles:** If `shell.declarativeDotfileHints` is non-empty (Nix, Chezmoi, GNU Stow, modular `conf.d`), recommend `--no-shell-rc` so `devmac` writes `~/.config/devmac/env.*` without editing shell RC files.

    ## 3. Preview & get explicit approval (`--dry-run`)

    Run the exact composed command with `--dry-run --json` and present **only actionable items** in three buckets:

    1. **Automated user-level changes** (no `sudo`)
    2. **Automated system-level changes** (`sudo` required)
    3. **Manual System Settings actions** (cannot be automated under SIP/TCC)

    Surface any warnings upfront: MDM-managed preferences (skip with `--skip`), cross-module RAM overcommit (`memoryBudget`), Cargo TOML table collisions (`~/.config/devmac/cargo-recommended.toml`), running apps that need a restart, or `<= v0.5.0` `sudo_local` PAM remediation. Wait for explicit confirmation before running live `apply`.

    ## 4. Apply & hand off `sudo` + System Settings cleanly

    - **Interactive TTY with cached `sudo`:** Run `devmac apply <flags> --yes`.
    - **Non-TTY agent shell or uncached `sudo` (`sudoCached == false`):**
      1. Run user-level rules yourself: `devmac apply <flags> --no-sudo --yes --json`.
      2. Hand the user the exact `followUpSudoCommand` from the JSON output to paste into their own terminal.
    - **Manual System Settings panes:** Run or give the user `followUpPanesCommand` (e.g., `devmac open-panes devtools spotlight --copy`) and call out four macOS gotchas:
      - **Spotlight Privacy hidden folders:** Press `Cmd+Shift+.` (show dotfiles) or `Cmd+Shift+G` (paste path).
      - **Developer Tools + multiplexers:** Toggle ON terminals, IDEs, *and* `tmux`/`zellij` binaries so child processes inherit the XProtect exemption.
      - **Scoped TCC:** Grant Full Disk Access only if tools read protected folders or run `sudo tmutil addexclusion -v`; Accessibility/Automation only if agents drive GUI apps.
      - **Touch ID inside `tmux`:** `devmac` refuses user-owned Homebrew `pam_reattach.so` in root PAM; for tmux Touch ID install a root-owned copy at `/Library/PAM/pam_reattach.so`.

    ## 5. Verify & wrap up

    - Once manual panes are toggled, offer `devmac ack security.dev-tools spotlight.privacy-guide` so future audits stay quiet.
    - Run `devmac status` to verify drift is clear.
    - Tell the user what to reload or restart (open a new shell or source `~/.config/devmac/env.*`; add a `~/.zshenv` hook if `zshrcEarlyReturnLine` was flagged and agents spawn non-interactive `zsh -c`; restart Finder, Dock, Xcode, or terminals if changed).
    - State the rollback command: `devmac revert` (latest run) or `devmac revert --all` (run `devmac ext resume` first if external offload is paused), and note that declared posture is saved in `~/.config/devmac/profile.json`.
    - For specific quarantined downloads/drivers, use `devmac unquarantine <path>` (verifies Apple/Developer ID trust chains and blocks broad directories).
    """
}
