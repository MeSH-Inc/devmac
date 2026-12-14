# yolomac

**One-time macOS developer & agentic workflow setup CLI.**

macOS defaults—aggressive Spotlight indexing (`mds_stores`), per-binary `syspolicyd`/XProtect scans on freshly compiled tests, a `256` soft file-descriptor ceiling, hourly local Time Machine APFS snapshots pinning deleted `target/`/`node_modules/` directories, and silent Local Network privacy drops—create severe drag and SSD wear during modern agentic development.

`yolomac` audits your Mac, shows a transparent dry-run plan, applies verified macOS 15 (Sequoia) / 26 (Tahoe) fixes across three tiered profiles, saves a timestamped backup receipt for one-command `yolomac revert`, and optionally sets up an **external APFS SSD + high-velocity agentic Rust build/cache pipeline**.

---

## Quickstart

```bash
# Build the zero-dependency Swift CLI
swift build -c release

# 1. Read-only health check (changes nothing)
.build/release/yolomac audit --profile agentic

# 2. Preview exact actions in dry-run mode
.build/release/yolomac apply --profile agentic --dry-run

# 3. Run the interactive setup wizard (includes external-SSD Rust options)
.build/release/yolomac wizard

# 4. Undo every automated change from the latest run
.build/release/yolomac revert --dry-run
.build/release/yolomac revert
```

---

## Tiered Profiles

| Profile | Included Scope |
|---|---|
| `standard` *(default)* | Apple-sanctioned developer defaults: Spotlight `~/DevBuild.noindex` + Privacy guide, Developer Tools (`Privacy_DevTools`), `DevToolsSecurity` + `_developer` group, update-safe Touch ID `sudo`, Time Machine cache exclusions, iCloud workspace hazard audit, `.DS_Store` off on USB/network, `maxfiles` `65536/524288` LaunchDaemon + shell `ulimit`, CrashReporter dialogs off, Git macOS perf (`fsmonitor`, `untrackedCache`, `precomposeUnicode`, `manyFiles`). |
| `agentic` | Everything in `standard` + App Nap disabled on detected terminals/IDEs, macOS 15/26 Local Network privacy pre-flight (`dns-sd`), TCC pre-flight panes, `HOMEBREW_CASK_OPTS="--no-quarantine"`, and `HOMEBREW_NO_AUTO_UPDATE=1`. |
| `yolo` | Everything in `agentic` + LaunchServices quarantine dialog off (`LSQuarantine=false`), AC-power idle sleep off (`pmset -c sleep 0 displaysleep 30`, battery untouched), and developer Finder/key-repeat QoL. *(Boot-volume Spotlight disable requires an additional explicit `--disable-boot-spotlight` opt-in.)* |

---

## Optional External-SSD & Agentic Rust Module

Protect your soldered Mac internal SSD and eliminate parallel-agent lock contention:

```bash
# Inspect mounted external volumes (enforces APFS; rejects ExFAT/FAT32)
yolomac volumes

# Dry-run external APFS Rust setup with Cargo 1.91+ build.build-dir + sccache
yolomac apply --profile agentic --rust \
  --ext-volume /Volumes/DevSSD \
  --rust-cache sccache \
  --dry-run

# Or opt in to next-gen APFS reflink/hardlink caching with kache or zccache
yolomac apply --profile agentic --rust \
  --ext-volume /Volumes/DevSSD \
  --rust-cache kache \
  --dry-run
```

What the Rust module configures:
- **External APFS volume prep**: Refuses ExFAT/FAT32/NTFS, creates `*.noindex` build/cache roots, disables Spotlight (`mdutil -i off`), and excludes the volume from Time Machine (`tmutil addexclusion -v`).
- **Zero-contention per-workspace routing**: Automatically uses native **Cargo 1.91+ `build.build-dir = "<ext>/yolomac-build.noindex/{workspace-path-hash}"`** (RFC 3371) so parallel coding agents across git worktrees never serialize on one `CARGO_TARGET_DIR` lock—falling back to a per-workspace wrapper (`~/.local/bin/yolomac-cargo`) on older Cargo.
- **Pluggable compiler cache**: Supports **`sccache`** (default, paired with a stable-`TMPDIR` user LaunchAgent so sandboxed agent subshells never poison the daemon), **`kache`** (blake3 + zero-copy APFS reflinks/hardlinks), or **`zccache`** (persistent daemon + `redb` + APFS reflinks).
- **Hardware-aware agentic concurrency caps**: Sizes `[build] jobs` and non-forced `[env]` thread caps (`RUST_TEST_THREADS`, `NEXTEST_TEST_THREADS`, `RAYON_NUM_THREADS`, `CMAKE_BUILD_PARALLEL_LEVEL`) from Apple Silicon P-cores and RAM.
- **SSD-friendly debug profile & Cargo 1.88+ cache GC**: `split-debuginfo = "unpacked"`, `debug = "line-tables-only"`, dependency `debug = false`, and `[cache] auto-clean-frequency = "1 day"`.
- **Non-destructive TOML protection**: Detects conflicting user-authored `[build]`/`[env]` tables in `~/.cargo/config.toml` and never emits broken duplicate TOML headers.

---

## Documentation

- [docs/SETTINGS-MATRIX.md](docs/SETTINGS-MATRIX.md) — Complete tabulated matrix of macOS settings, automation modes, and deprecated myths avoided (`.metadata_never_index`, `spctl --global-disable`, `VolumeConfiguration.plist` hacks, ExFAT build drives).
- [docs/RUST-CACHING-RESEARCH.md](docs/RUST-CACHING-RESEARCH.md) — 2026 comparative research on Cargo `build.build-dir`, `sccache`, `kache`, `zccache`, Cargo cache GC, and Apple Silicon linkers.

---

## Safety & Reversibility

- **Dry-run everywhere**: Every mutating command (`apply`, `revert`, `wizard`) supports `--dry-run`.
- **Byte-for-byte file backups**: Before modifying `~/.zshrc`, `~/.config/yolomac/env.zsh`, `~/.cargo/config.toml`, or `/etc/pam.d/sudo_local`, `yolomac` saves backups under `~/.config/yolomac/backups/<receipt-id>/` and records exact pre-change values in `~/.config/yolomac/latest-receipt.json`.
- **No SIP/TCC tampering**: `yolomac` never disables SIP, never hacks `TCC.db`, and never silently modifies protected Spotlight stores; where macOS mandates GUI consent, `yolomac` opens the exact verified `x-apple.systempreferences:` pane (`yolomac open-panes`).
