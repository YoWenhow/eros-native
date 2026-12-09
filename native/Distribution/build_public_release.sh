#!/usr/bin/env bash
# GitHub-hosted macOS build. The Linux build and signing tools are independent.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
out=$1
cd "$(dirname "$0")/.."
lock=Configuration/toolchain-lock.json

lock_value() {
    python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); print(data[sys.argv[2]][sys.argv[3]])' "$lock" "$1" "$2"
}

xcode=$(lock_value xcode selectedVersion)
xcode_build=$(lock_value xcode build)
sdk=$(lock_value darwinSDK version)
minimum=$(python3 -c 'import json; print(json.load(open("Configuration/toolchain-lock.json"))["deploymentTarget"])')
export DEVELOPER_DIR="/Applications/Xcode_${xcode}.app/Contents/Developer"
version=$(xcodebuild -version)
printf '%s\n' "$version"
grep -Fx "Xcode $xcode" <<< "$version"
grep -Fx "Build version $xcode_build" <<< "$version"
test "$(xcrun --sdk iphoneos --show-sdk-version)" = "$sdk"
xcrun swift --version

tools=$(mktemp -d)
trap 'rm -rf -- "$tools"' EXIT
url=$(lock_value xtool macOSSource)
sha=$(lock_value xtool macOSSHA256)
curl --proto '=https' --fail --silent --show-error --location --retry 3 \
    --max-time 180 --output "$tools/xtool.zip" "$url"
printf '%s  %s\n' "$sha" "$tools/xtool.zip" | shasum -a 256 --check
ditto -x -k "$tools/xtool.zip" "$tools"
export PATH="$tools/xtool.app/Contents/Resources/bin:$PATH"

if [[ "$GITHUB_EVENT_NAME" == push ]]; then
    git merge-base --is-ancestor HEAD refs/remotes/origin/main
fi
mkdir -p "$out"
python3 -B Distribution/prepare_release.py "$out" --check-version
swift package resolve --force-resolved-versions
xtool dev build --configuration release --triple "arm64-apple-ios$minimum" --ipa
python3 -B Distribution/prepare_release.py "$out" --ipa xtool/ErosNative.ipa
