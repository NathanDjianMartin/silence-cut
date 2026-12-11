#!/bin/bash
# Build SilenceCut.app (host app + FCP Workflow Extension) with Command Line Tools only.
set -euo pipefail
cd "$(dirname "$0")"
SDK=/Library/Developer/SDKs/WorkflowExtensionSDK.sdk
OUT=build/SilenceCut.app
rm -rf build && mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/PlugIns/SilenceCutExt.appex/Contents/MacOS"

swiftc -O -target arm64-apple-macos26.0 -o "$OUT/Contents/MacOS/SilenceCut" App/main.swift
cp App.plist "$OUT/Contents/Info.plist"
mkdir -p "$OUT/Contents/Resources" && cp Assets/AppIcon.icns "$OUT/Contents/Resources/"

# Relay that runs the `claude` command for the sandboxed extension (started by launchd, see install.sh).
mkdir -p "$OUT/Contents/Helpers"
swiftc -O -target arm64-apple-macos26.0 -o "$OUT/Contents/Helpers/silencecut-bridge" Bridge/main.swift
# Mode « Tout le projet » : script lancé par le relais, et les consignes données à Claude.
cp Projet/montage_projet.py Projet/montage_projet.md Projet/effets_lumix.xml "$OUT/Contents/Resources/"

APPEX="$OUT/Contents/PlugIns/SilenceCutExt.appex"
# ProExtensionHost vient de Final Cut : Creator Studio d'abord, puis Final Cut classique s'il est installé.
swiftc -O -target arm64-apple-macos26.0 -application-extension -parse-as-library \
  -module-name SilenceCutExt \
  -F "$SDK/Library/Frameworks" -L "$SDK/usr/lib" -lProExtension \
  -Xlinker -e -Xlinker _ProExtensionMain \
  -Xlinker -rpath -Xlinker "/Applications/Final Cut Pro Creator Studio.app/Contents/Frameworks" \
  -Xlinker -rpath -Xlinker "/Applications/Final Cut Pro.app/Contents/Frameworks" \
  -framework ProExtensionHost -framework Speech -import-objc-header Bridging-Header.h -Xcc -I"$SDK/usr/include" \
  -o "$APPEX/Contents/MacOS/SilenceCutExt" Sources/*.swift
cp Extension.plist "$APPEX/Contents/Info.plist"
mkdir -p "$APPEX/Contents/Resources" && cp Assets/ExtensionIcon.icns "$APPEX/Contents/Resources/"

IDENTITY="${IDENTITY:--}"
# Signature ad hoc : par défaut macOS reconnaît l'app à son empreinte (cdhash), qui change à chaque build, et redemande
# l'accès au disque externe (« volume amovible ») à chaque fois. On fixe l'exigence sur l'identifiant du bundle, stable
# d'un build à l'autre, pour que l'autorisation donnée une fois reste.
req() { echo "=designated => identifier \"$1\""; }
codesign --force --sign "$IDENTITY" -r "$(req com.nathan.silencecut.extension)" --entitlements Extension.entitlements "$APPEX"
codesign --force --sign "$IDENTITY" -r "$(req com.nathan.silencecut.bridge)" --identifier com.nathan.silencecut.bridge \
  "$OUT/Contents/Helpers/silencecut-bridge"
codesign --force --sign "$IDENTITY" -r "$(req com.nathan.silencecut)" "$OUT"
echo "OK -> $OUT"
