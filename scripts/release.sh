#!/usr/bin/env bash
# Build, sign, notarize, and package a universal macOS release of yolomac.
#
# Signing & notarization read environment variables only (no hardcoded credentials):
#   APPLE_SIGNING_IDENTITY   "Developer ID Application: <Org> (<TEAM_ID>)"
#   APPLE_NOTARY_PROFILE     Keychain profile name for `xcrun notarytool`
#
# Usage:
#   ./scripts/release.sh                  # Universal signed + notarized release
#   ./scripts/release.sh --unsigned-local # Local dry-run universal archive (no signing/notary)

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

unsigned_local=0
github_repo="${YOLOMAC_GITHUB_REPO:-MeSH-Inc/yolomac}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --unsigned-local) unsigned_local=1; shift ;;
    --repo) github_repo="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

version="$(sed -n 's/.*versionString = "\([^"]*\)".*/\1/p' Sources/YoloMacCore/CLI/CLIOptions.swift | head -n 1)"
if [[ -z "$version" ]]; then
  echo "Failed to extract versionString from Sources/YoloMacCore/CLI/CLIOptions.swift" >&2
  exit 1
fi

if (( unsigned_local == 0 )); then
  if [[ -z "${APPLE_SIGNING_IDENTITY:-}" || "${APPLE_SIGNING_IDENTITY}" != "Developer ID Application:"* ]]; then
    echo "Error: APPLE_SIGNING_IDENTITY must be set to a 'Developer ID Application: ...' identity (or pass --unsigned-local)." >&2
    exit 1
  fi
  if [[ -z "${APPLE_NOTARY_PROFILE:-}" ]]; then
    echo "Error: APPLE_NOTARY_PROFILE must be set to a notarytool keychain profile (or pass --unsigned-local)." >&2
    exit 1
  fi
fi

echo "==> Running swift test"
swift test

echo "==> Building universal release binary (arm64 + x86_64) for yolomac v${version}"
swift build -c release --arch arm64 --arch x86_64

bin_path="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/yolomac"
if [[ ! -x "$bin_path" ]]; then
  echo "Expected universal binary not found at $bin_path" >&2
  exit 1
fi
lipo -info "$bin_path"

dist_dir="${repo_root}/dist/v${version}"
rm -rf "$dist_dir"
mkdir -p "$dist_dir"
staged_bin="${dist_dir}/yolomac"
cp "$bin_path" "$staged_bin"
chmod 0755 "$staged_bin"

if (( unsigned_local == 0 )); then
  echo "==> Signing universal binary with Developer ID"
  codesign --force --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY" "$staged_bin"
  codesign --verify --strict --verbose=2 "$staged_bin"

  notary_zip="${dist_dir}/yolomac-v${version}-notary.zip"
  ditto -c -k --keepParent "$staged_bin" "$notary_zip"
  echo "==> Submitting to Apple notarization service (profile: ${APPLE_NOTARY_PROFILE})"
  xcrun notarytool submit "$notary_zip" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
  rm -f "$notary_zip"
else
  echo "==> Skipping Developer ID signing and notarization (--unsigned-local)"
fi

tarball="yolomac-v${version}-universal-apple-darwin.tar.gz"
tar -C "$dist_dir" -czf "${dist_dir}/${tarball}" yolomac
sha256="$(shasum -a 256 "${dist_dir}/${tarball}" | awk '{print $1}')"
printf "%s  %s\n" "$sha256" "$tarball" > "${dist_dir}/SHA256SUMS"

cat > "${dist_dir}/yolomac.rb" <<EOF
class Yolomac < Formula
  desc "One-time macOS developer and agentic workflow setup CLI"
  homepage "https://github.com/${github_repo}"
  url "https://github.com/${github_repo}/releases/download/v${version}/${tarball}"
  sha256 "${sha256}"
  license "MIT"
  depends_on :macos

  def install
    bin.install "yolomac"
    generate_completions_from_executable(bin/"yolomac", "completions", shells: [:bash, :zsh, :fish])
  end

  test do
    assert_match "yolomac ${version}", shell_output("#{bin}/yolomac --version")
    output = shell_output("#{bin}/yolomac list --json")
    assert_match "limits.maxfiles", output
  end
end
EOF

echo ""
echo "==> Release artifacts ready in ${dist_dir}:"
ls -lh "$dist_dir"
echo ""
echo "SHA-256: ${sha256}"
