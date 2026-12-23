#!/bin/bash
# Prepare native dependencies and regenerate Swiftlight's shared Xcode files.
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
  --check|--generate-only)
    if [[ $# != 1 ]]; then
      echo "Use $1 on its own" >&2
      exit 2
    fi
    ;;
  *) scripts/bootstrap-dependencies.sh "$@" ;;
esac

# Pin the upstream macOS distribution, including its templates. Never use a
# different generator from PATH or execute an unverified cached download.
version=2.49.1
sha256=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
archive=".build/xcodegen-$version.zip"
mkdir -p .build
tmp=$(mktemp -d "$PWD/.build/project.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
if [[ -f "$archive" ]]; then
  cp "$archive" "$tmp/download.zip"
else
  curl -fsSL --retry 3 "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip" -o "$tmp/download.zip"
fi
if ! (cd "$tmp" && echo "$sha256  download.zip" | shasum -a 256 -c -); then
  echo "XcodeGen $version checksum mismatch. Check the download and remove $archive if cached." >&2
  exit 1
fi
unzip -q "$tmp/download.zip" -d "$tmp"
if [[ ! -f "$archive" ]]; then
  mv "$tmp/download.zip" "$archive"
fi

# XcodeGen names the root package after the checkout and reads xcconfig
# includes. Use a stable name and expose only shared inputs, never Local.xcconfig.
stage="$tmp/Swiftlight"
mkdir "$stage"
cp project.yml Signing.xcconfig "$stage/"
for input in App Sources Tests Packages Package.swift; do
  ln -s "$PWD/$input" "$stage/$input"
done
"$tmp/xcodegen/bin/xcodegen" generate --no-env --spec "$stage/project.yml"

# Preserve Xcode's launch diagnostics that XcodeGen 2.49.1 doesn't model.
project=Swiftlight.xcodeproj
scheme="$project/xcshareddata/xcschemes/Swiftlight.xcscheme"
sed -i '' '
  /<LaunchAction$/a\
      checkedAllocationsOption = "1"\
      showGraphicsOverview = "Yes"
  /<\/LaunchAction>/i\
      <MetalAPIValidationSettings isEnabled = "No"/>
' "$stage/$scheme"

# Never rewrite a developer's workspace, user data or Xcode Cloud manifest.
for path in "$project/project.pbxproj" "$scheme"; do
  if ! cmp -s "$stage/$path" "$path"; then
    if [[ "${1:-}" == --check ]]; then
      echo "Stale $path. Run scripts/setup-project.sh --generate-only and commit the result." >&2
      exit 1
    fi
    mkdir -p "$(dirname "$path")"
    cp "$stage/$path" "$path"
  fi
done
