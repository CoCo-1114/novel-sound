#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Darwin ]]; then echo 'macOS with Xcode is required.' >&2; exit 1; fi
version="$(sed -n 's/^version:[[:space:]]*//p' "$ROOT/pubspec.yaml" | tr -d '\r')"
if [[ "$version" != '1.0.209+225' ]]; then
  echo "No verified iOS archives for App version $version" >&2; exit 1
fi
core="$ROOT/prebuilt/core"
# SHA256 pinned for core-v1.0.209+225 at 620d1d9b031c00e49628abc05401ac5b82d3f12a; verified from novel-core Release metadata.
(
  cd "$core"
  shasum -a 256 -c <<'SUMS'
25029bee46ab2a4ef55d63804764ec5d2259bea9173e400136b495014462e4f7  fqapi_core-1.0.209+225-ios-arm64.a
4f99dabb3849a413ca477b69326bcfc3858c310faf42983ec7a8964ce48bfb31  fqapi_core-1.0.209+225-ios-sim-arm64.a
1375aed00e3d49b5f1e730fc7dc8f100ee57d662c59a2b0e657b697a4c3c02af  fqapi_core-1.0.209+225-ios-sim-x86_64.a
SUMS
)
device="$core/fqapi_core-$version-ios-arm64.a"
sim_arm="$core/fqapi_core-$version-ios-sim-arm64.a"
sim_intel="$core/fqapi_core-$version-ios-sim-x86_64.a"
xcrun lipo "$device" -verify_arch arm64
xcrun lipo "$sim_arm" -verify_arch arm64
xcrun lipo "$sim_intel" -verify_arch x86_64
mkdir -p "$ROOT/ios/Frameworks/iphoneos" "$ROOT/ios/Frameworks/iphonesimulator"
cp "$device" "$ROOT/ios/Frameworks/iphoneos/libfqapi_core.a"
# Only simulator slices may share a fat archive; device arm64 has a different platform.
sim_library="$ROOT/ios/Frameworks/iphonesimulator/libfqapi_core.a"
xcrun lipo -create "$sim_arm" "$sim_intel" -output "$sim_library"
# Xcode 27's lipo can interpret a second architecture as another input file.
for arch in arm64 x86_64; do
  xcrun lipo "$sim_library" -verify_arch "$arch" || {
    echo "Failed to verify $arch in $sim_library" >&2
    exit 1
  }
done
