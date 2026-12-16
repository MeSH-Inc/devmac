# AGENTS.md

## Guiding a user through `devmac`

For the full operator playbook (fast `devmac discover --json` probe, plain-English interview, `--dry-run` preview, `sudo`/GUI handoff, and rollback verification), run:

```bash
devmac guide
```

Or read the identical portable skill in [skills/devmac/SKILL.md](skills/devmac/SKILL.md).

---

## Repository maintenance rules

For agents modifying `devmac` itself:

- Keep `Package.swift` free of external SwiftPM dependencies (`macOS 14+`, Swift 6+).
- Run `swift build --product devmac && DEVMAC_REQUIRE_CLI_BINARY=1 swift test` before committing (includes sandboxed `CLIIntegrationTests` and doc-parity checks).
- Keep `Sources/DevMacCore/CLI/AgentGuide.swift` and `skills/devmac/SKILL.md` identical (enforced by unit tests), and keep every rule ID in `RuleRegistry.allRules()` documented in `docs/SETTINGS-MATRIX.md`.
- Never replace `LiveCommandRunner.runForeground` (`Darwin.posix_spawn`) with `Foundation.Process` for TTY commands (`sudo -v`, `caffeinate`); `Foundation.Process` sets `POSIX_SPAWN_SETPGROUP`, which triggers `SIGTTOU` when `sudo` disables terminal echo.
- Stage files destined for `sudo install` inside a user-private `0700` directory (`~/.config/devmac/tmp/`, mode `0600`), never `/tmp`.
- Keep the repository free of host-specific paths, personal usernames, account emails, and hardcoded signing credentials.
