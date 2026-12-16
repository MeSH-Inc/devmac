#!/usr/bin/env bash
# Build, sign, notarize, and package a universal macOS release of devmac.
#
# Signing & notarization read environment variables only (no hardcoded credentials):
#   APPLE_SIGNING_IDENTITY   "Developer ID Application: <Org> (<TEAM_ID>)"
#   APPLE_NOTARY_PROFILE     Keychain profile name for `xcrun notarytool`
#
# Usage:
#   ./scripts/release.sh                  # Universal signed + notarized release
#   ./scripts/release.sh --unsigned-local # Local dry-run universal archive (no signing/notary)
#   ./scripts/release.sh --force          # Overwrite existing dist/v<version>

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

unsigned_local=0
force_overwrite=0
github_repo="${DEVMAC_GITHUB_REPO:-MeSH-Inc/devmac}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --unsigned-local) unsigned_local=1; shift ;;
    --force) force_overwrite=1; shift ;;
    --repo)
      if [[ $# -lt 2 ]]; then
        echo "Error: --repo requires a value." >&2
        exit 2
      fi
      github_repo="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

version="$(sed -n 's/.*versionString = "\([^"]*\)".*/\1/p' Sources/DevMacCore/CLI/CLIOptions.swift | head -n 1)"
if [[ -z "$version" ]]; then
  echo "Failed to extract versionString from Sources/DevMacCore/CLI/CLIOptions.swift" >&2
  exit 1
fi

dist_dir="${repo_root}/dist/v${version}"
if [[ -e "$dist_dir" && "$force_overwrite" -eq 0 ]]; then
  echo "Error: ${dist_dir} already exists. Pass --force to overwrite." >&2
  exit 1
fi

if (( unsigned_local == 0 )); then
  # DM-16: Check git repository state explicitly so git failures never look like a clean working tree.
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Error: not inside a valid git working tree." >&2
    exit 1
  fi
  head_commit="$(git rev-parse --verify HEAD)"
  git_status="$(git status --porcelain)"
  if [[ -n "$git_status" ]]; then
    echo "Error: working tree is dirty. Commit or stash changes before cutting a signed release (or pass --unsigned-local)." >&2
    exit 1
  fi
  if git show-ref --verify --quiet "refs/tags/v${version}"; then
    tag_commit="$(git rev-parse "refs/tags/v${version}^{commit}")"
    if [[ "$tag_commit" != "$head_commit" ]]; then
      echo "Error: git tag v${version} points to ${tag_commit}, not HEAD (${head_commit})." >&2
      exit 1
    fi
  fi
  if ! grep -Fq "## [${version}]" CHANGELOG.md; then
    echo "Error: CHANGELOG.md is missing a '## [${version}]' release heading." >&2
    exit 1
  fi
  if [[ -z "${APPLE_SIGNING_IDENTITY:-}" || "${APPLE_SIGNING_IDENTITY}" != "Developer ID Application:"* ]]; then
    echo "Error: APPLE_SIGNING_IDENTITY must be set to a 'Developer ID Application: ...' identity (or pass --unsigned-local)." >&2
    exit 1
  fi
  if [[ -z "${APPLE_NOTARY_PROFILE:-}" ]]; then
    echo "Error: APPLE_NOTARY_PROFILE must be set to a notarytool keychain profile (or pass --unsigned-local)." >&2
    exit 1
  fi
fi

# DM-18: Build the CLI product first and fail if CLIIntegrationTests cannot locate the devmac binary.
echo "==> Building devmac CLI product and running swift test (CLI integration required)"
swift build --product devmac
DEVMAC_REQUIRE_CLI_BINARY=1 swift test

echo "==> Building universal release binary (arm64 + x86_64) for devmac v${version}"
swift build -c release --arch arm64 --arch x86_64

bin_path="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/devmac"
if [[ ! -x "$bin_path" ]]; then
  echo "Expected universal binary not found at $bin_path" >&2
  exit 1
fi
archs="$(lipo -archs "$bin_path")"
echo "Universal binary architectures: ${archs}"
if [[ " ${archs} " != *" arm64 "* || " ${archs} " != *" x86_64 "* ]]; then
  echo "Error: expected universal binary containing both arm64 and x86_64 (got: ${archs})." >&2
  exit 1
fi

# DM-17: Stage all release artifacts in a unique temp directory and publish atomically into dist/v<version>.
mkdir -p "${repo_root}/dist"
staging_dir="$(mktemp -d "${repo_root}/dist/.staging-v${version}.XXXXXX")"
notary_zip=""
cleanup() {
  if [[ -n "$notary_zip" && -f "$notary_zip" ]]; then
    rm -f "$notary_zip"
  fi
  if [[ -n "${staging_dir:-}" && -d "$staging_dir" ]]; then
    rm -rf "$staging_dir"
  fi
}
trap cleanup EXIT

staged_bin="${staging_dir}/devmac"
cp "$bin_path" "$staged_bin"
chmod 0755 "$staged_bin"

actual_version="$("$staged_bin" --version)"
if [[ "$actual_version" != "devmac ${version}" ]]; then
  echo "Error: staged binary reported '${actual_version}', expected 'devmac ${version}'." >&2
  exit 1
fi

if (( unsigned_local == 0 )); then
  echo "==> Signing universal binary with Developer ID"
  codesign --force --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY" "$staged_bin"
  codesign --verify --strict --verbose=2 "$staged_bin"

  notary_zip="${staging_dir}/devmac-v${version}-notary.zip"
  ditto -c -k --keepParent "$staged_bin" "$notary_zip"
  echo "==> Submitting to Apple notarization service (profile: ${APPLE_NOTARY_PROFILE})"
  notary_json="$(xcrun notarytool submit "$notary_zip" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait --output-format json)"
  notary_status="$(printf '%s' "$notary_json" | /usr/bin/plutil -extract status raw - 2>/dev/null || true)"
  notary_id="$(printf '%s' "$notary_json" | /usr/bin/plutil -extract id raw - 2>/dev/null || true)"
  echo "Notarization status: ${notary_status:-unknown} (id: ${notary_id:-unknown})"
  if [[ "$notary_status" != "Accepted" ]]; then
    echo "Error: Apple notarization did not return Accepted (status=${notary_status:-unknown})." >&2
    if [[ -n "$notary_id" ]]; then
      xcrun notarytool log "$notary_id" --keychain-profile "$APPLE_NOTARY_PROFILE" >&2 || true
    fi
    exit 1
  fi
  rm -f "$notary_zip"
  notary_zip=""
else
  echo "==> Skipping Developer ID signing and notarization (--unsigned-local)"
fi

tarball="devmac-v${version}-universal-apple-darwin.tar.gz"
COPYFILE_DISABLE=1 tar -C "$staging_dir" -czf "${staging_dir}/${tarball}" devmac
if tar -tzf "${staging_dir}/${tarball}" | grep -Eq '(^|/)\._'; then
  echo "Error: AppleDouble (._*) metadata entry leaked into ${tarball}." >&2
  exit 1
fi
sha256="$(shasum -a 256 "${staging_dir}/${tarball}" | awk '{print $1}')"
printf "%s  %s\n" "$sha256" "$tarball" > "${staging_dir}/SHA256SUMS"

cat > "${staging_dir}/devmac.rb" <<EOF
class Devmac < Formula
  desc "One-time macOS developer and agentic workflow setup CLI"
  homepage "https://github.com/${github_repo}"
  url "https://github.com/${github_repo}/releases/download/v${version}/${tarball}"
  sha256 "${sha256}"
  license "MIT"
  depends_on macos: :sonoma

  def install
    bin.install "devmac"
    generate_completions_from_executable(bin/"devmac", "completions", shells: [:bash, :zsh, :fish])
  end

  test do
    assert_match "devmac ${version}", shell_output("#{bin}/devmac --version")
    output = shell_output("#{bin}/devmac list --json")
    assert_match "limits.maxfiles", output
  end
end
EOF

if (( force_overwrite == 1 )); then
  rm -rf "$dist_dir"
fi
if ! mv -n "$staging_dir" "$dist_dir" || [[ -d "$staging_dir" ]]; then
  echo "Error: ${dist_dir} appeared concurrently; pass --force to overwrite." >&2
  exit 1
fi
staging_dir=""

echo ""
echo "==> Release artifacts ready in ${dist_dir}:"
ls -lh "$dist_dir"
echo ""
echo "SHA-256: ${sha256}"
