# Rust Build Caching & External SSD Research (macOS, 2026)

High-velocity agentic Rust development on macOS hits three compounding walls simultaneously:

1. **Internal SSD wear (TBW) & capacity exhaustion**: Active Rust workspaces routinely produce 10–100+ GiB of `target/` artifacts; multiple git worktrees multiply that linearly.
2. **Cargo workspace lock contention**: Pointing every repo to a single global `CARGO_TARGET_DIR` collapses all parallel agents behind one `.cargo-lock` file.
3. **Cache misses & daemon hazards across git worktrees**: Compilers embed workspace paths, incremental compilation bypasses traditional wrappers, and sandboxed agent temp dirs can poison long-lived cache servers.

---

## Comparative Matrix (2026)

| Approach / Tool | Role | Multi-Agent / Worktree Safety | Disk Dedup on APFS | Distribution / Maturity | Verdict in `devmac` |
|---|---|---|---|---|---|
| **Cargo `build.build-dir` (`{workspace-path-hash}`)** *(Rust 1.91+, RFC 3371)* | Splits heavy intermediate build artifacts (`deps/`, `incremental/`, `build/`, `.fingerprint/`) from final `target/` outputs | **Excellent** — each workspace/worktree gets an isolated hashed build dir with zero lock contention | Isolated per workspace (no cross-workspace dedup alone) | Built into stable Cargo (1.91+) | **Default routing layer** for Rust ≥ 1.91 when using an external APFS SSD |
| **Per-workspace external `target` routing** *(wrapper / symlink fallback)* | Routes entire `target/` per workspace onto external APFS volume | **Excellent** — independent lock per workspace/worktree | Isolated per workspace | Works on Rust < 1.91 and older toolchains | **Automatic fallback** when Cargo < 1.91 or `--rust-routing wrapper` |
| **Global `CARGO_TARGET_DIR`** | Single shared target directory | **Poor for parallel agents** — serializes simultaneous Cargo runs on one lockfile | Reuses deps across projects sharing identical flags | Built into all Cargo versions | Opt-in `--rust-routing global` (single-agent only) |
| **`sccache`** *(Mozilla)* | `RUSTC_WRAPPER` compiler cache (local disk + S3/R2/GCS/Redis) | **Good** — safe concurrent daemon access; pairs with split `build-dir` to recover cross-workspace dep reuse | Stores compressed blobs (writes fresh copies on restore; no APFS reflinks) | **Most mature**; bottled on Homebrew (`brew install sccache`) | **Default cache backend** (`--rust-cache sccache`), paired with stable-`TMPDIR` server pre-start |
| **`kache`** *(`kunobi-ninja/kache`)* | Rust-first content-addressed `RUSTC_WRAPPER` (blake3 + SQLite) | **Excellent** — designed specifically for multi-worktree Rust builds | **Zero-copy APFS reflinks / hardlinks** (1 physical copy across N worktrees!) + auto Spotlight/TM exclusion | Newer ecosystem; install via release binary / `cargo install` | **First-class opt-in backend** (`--rust-cache kache`) for worktree-heavy APFS setups |
| **`zccache`** *(`zackees/zccache`)* | Persistent-daemon `RUSTC_WRAPPER` (`redb` + in-memory `DashMap` + FS watcher) | **Excellent** — avoids per-invocation cold startup overhead | **APFS reflinks / hardlinks** | Newer ecosystem; Rust + C/C++ + Emscripten | **First-class opt-in backend** (`--rust-cache zccache`) |
| **Cargo Auto Cache GC** *(Rust 1.88+)* | Cleans stale downloaded crates/indexes in `$CARGO_HOME` | Safe (skips when `--offline`/`--frozen`) | Reclaims global registry cache automatically | Built into stable Cargo (1.88+) | Configured via `[cache] auto-clean-frequency = "1 day"` |
| **`cachepot`** | Historical `sccache` fork | — | — | **Archived / superseded** by upstream `sccache` | Do not use |
| **`mold` / `zld` / `lld` on macOS** | Alternative linkers | — | — | Obsolete/discouraged on Apple Silicon Mach-O | Skip on macOS; use Apple's native `ld_prime` + `split-debuginfo = "unpacked"` |
| **`rustc_codegen_cranelift` (`cg_clif`)** | Fast debug codegen backend (replaces LLVM in dev) | Orthogonal to caching (2–5× faster codegen) | Separate target/build cache recommended | Nightly-only (`-Z codegen-backend=cranelift`) | Optional power-user add-on; not enabled globally by default |

---

## Why `build.build-dir` + Compiler Cache Is the Sweet Spot

Neither layer alone solves everything:

- **Cargo `build.build-dir`** (Rust 1.91+) solves **SSD wear + lock contention** cleanly in native `~/.cargo/config.toml`:
  ```toml
  [build]
  build-dir = "/Volumes/DevSSD/devmac-build.noindex/{workspace-path-hash}"
  ```
  All heavy intermediate writes land on the external APFS SSD (in a Spotlight-excluded `.noindex` directory on a volume with `mdutil -i off` and `tmutil addexclusion -v`), final executables remain in `<repo>/target/`, and parallel agents across 5 worktrees never block each other.
- **A `rustc-wrapper` (`sccache`, `kache`, or `zccache`)** recovers **cross-workspace & cross-worktree dependency reuse** that isolated build dirs give up—identical registry crates (`serde`, `syn`, `tokio`, `sqlx-core`, `aws-lc-rs`) compile once and restore across every repo and worktree.

### Critical Real-World Agentic Guardrails Built Into `devmac`

1. **Stable-`TMPDIR` LaunchAgent for `sccache`**: `sccache` runs a long-lived background daemon that inherits the environment of whichever process starts it first. If a sandboxed coding agent launches Cargo with an ephemeral private `TMPDIR` and deletes it afterward, every later compile on the machine fails until `sccache --stop-server`. `devmac` installs a lightweight user LaunchAgent that keeps `sccache`'s server anchored to the stable host `TMPDIR`.
2. **APFS Enforcement on External Drives**: `devmac` queries `diskutil info -plist` and **refuses ExFAT / FAT32 / NTFS** volumes for Rust builds because they lack POSIX permissions, symlinks, hardlinks, and APFS copy-on-write clones.
3. **Hardware-Aware Agentic Concurrency Caps**: Instead of letting 4 parallel coding agents each spawn `N_cores` compiler jobs + unbounded `rayon` / `nextest` / `cmake` threads (causing swap storms), `devmac` inspects Apple Silicon performance cores (`hw.perflevel0.physicalcpu`) and RAM (`hw.memsize`) to set bounded `[build] jobs` and non-forced (`force = false`) `[env]` thread defaults (`RUST_TEST_THREADS`, `NEXTEST_TEST_THREADS`, `RAYON_NUM_THREADS`, `CMAKE_BUILD_PARALLEL_LEVEL`).
4. **SSD-Write-Friendly Debug Profile (Default under `--rust`, opt out via `--no-rust-ssd-profile`)**:
   - `split-debuginfo = "unpacked"` skips slow, write-heavy `dsymutil` bundling on macOS.
   - `debug = "line-tables-only"` in `[profile.dev]` + `debug = false` in `[profile.dev.package."*"]` cuts object-file write amplification dramatically while keeping readable panic backtraces.
5. **Incremental vs. Cache Trade-Off**: Cargo's default `incremental = true` skips `sccache` for local workspace crates (while still letting `sccache` cache every non-incremental registry dependency!). For ephemeral agent worktrees, passing `CARGO_INCREMENTAL=0` (or using `kache` with APFS reflinks) maximizes cross-worktree hits and slashes `incremental/` disk bloat.

---

## Recommended Non-Default Rust Tooling on macOS Apple Silicon

| Tool | Role | Verdict |
|---|---|---|
| **`cargo-nextest`** | Per-test process isolation, fast parallel scheduling, clean LLM-friendly output, hard per-test timeouts (`slow-timeout` / `terminate-after`) | **Must-have** *(pair with macOS Developer Tools exemption so `syspolicyd` doesn't scan every test binary)* |
| **`cargo-binstall`** | Fetches pre-built macOS ARM64 binaries instead of compiling Cargo plugins from source | **Must-have** *(saves minutes + SSD writes)* |
| **`cargo-hakari`** | Generates a `workspace-hack` crate to unify dependency feature flags across multi-crate workspaces | **High ROI** for 5+ crate workspaces *(stops 10×–50× duplicate `serde`/`tokio`/`sqlx-core` feature-variant rebuilds)* |
| **`cargo-sweep`** | Prunes stale workspace `target/` / `build-dir` artifacts older than N days or from old toolchains | **Recommended** alongside Cargo 1.88+ global cache GC |
| **`bacon`** | Low-overhead background `check`/`clippy`/`nextest` TUI watcher | **Recommended** for human inner loop |
| **`rustc_codegen_cranelift`** | Nightly-only fast debug codegen backend (2–4× faster codegen on Apple Silicon) | **Selective opt-in** per pure-Rust repo (keep out of global default config) |
| **`wild` / `mold` / `zld` / `lld`** | Alternative linkers | **Skip on macOS** (`wild` targets Linux/Wasm; Apple's native `ld_prime` + `split-debuginfo = "unpacked"` wins on Mach-O) |
