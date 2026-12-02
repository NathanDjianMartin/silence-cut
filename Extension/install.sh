#!/bin/bash
# Install build/SilenceCut.app into ~/Applications and register the extension with macOS.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf ~/Applications/SilenceCut.app && mkdir -p ~/Applications
cp -R build/SilenceCut.app ~/Applications/
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R -trusted ~/Applications/SilenceCut.app
pluginkit -a ~/Applications/SilenceCut.app/Contents/PlugIns/SilenceCutExt.appex
pluginkit -e use -i com.nathan.silencecut.extension
# Relay for the `claude` command, started at login and kept alive by launchd.
AGENT=~/Library/LaunchAgents/com.nathan.silencecut.bridge.plist
mkdir -p ~/Library/LaunchAgents
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>com.nathan.silencecut.bridge</string>
	<key>ProgramArguments</key><array><string>$HOME/Applications/SilenceCut.app/Contents/Helpers/silencecut-bridge</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>StandardErrorPath</key><string>$HOME/Library/Logs/silencecut-bridge.log</string>
</dict></plist>
PLIST
launchctl bootout "gui/$(id -u)/com.nathan.silencecut.bridge" 2>/dev/null || true
# bootout returns before the agent is gone: retry until launchd accepts it again.
for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl bootstrap "gui/$(id -u)" "$AGENT" 2>/dev/null && break; sleep 0.5; done
sleep 1
curl -s http://127.0.0.1:47821/health && echo

echo "Installé. Relancez Final Cut Pro (Fenêtre > Extensions > SilenceCut)."
