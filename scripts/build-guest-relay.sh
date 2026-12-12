#!/bin/bash
# Build local previews. Distribution signing and notarization are separate release steps.
set -euo pipefail
cd "$(dirname "$0")/.."
rid=${1:-osx-arm64}
case "$rid" in
    osx-arm64|osx-x64) ext="" ;;
    win-x64|win-arm64) ext=.exe ;;
    *) echo "Expected osx-arm64, osx-x64, win-x64 or win-arm64" >&2; exit 2 ;;
esac
out="$PWD/build/relay/$rid"
mkdir -p "$out"
dotnet publish GuestRelay/GuestRelay.csproj -c Release -r "$rid" --self-contained true \
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
    -p:EnableCompressionInSingleFile=true -p:DebugType=None -p:DebugSymbols=false \
    -o "$out/publish"
cd "$out"
cp "publish/GuestRelay$ext" "Casement Relay$ext"
if [[ $rid == osx-* ]]; then
    codesign --force --sign - "Casement Relay"
    codesign --verify --strict "Casement Relay"
fi
# Replace the archive as a unit so it never retains obsolete entries.
zip -q -X - "Casement Relay$ext" > "Casement-Relay-$rid.zip.tmp"
mv "Casement-Relay-$rid.zip.tmp" "Casement-Relay-$rid.zip"
echo "$out/Casement-Relay-$rid.zip"
