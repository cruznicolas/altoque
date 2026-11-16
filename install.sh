#!/bin/zsh
# Builds Altoque, installs it to ~/.local/bin and registers a launch agent that
# starts it at login and restarts it if it quits. Safe to rerun.
set -euo pipefail
cd "$(dirname "$0")"

BIN="$HOME/.local/bin/altoque"
LABEL=local.altoque
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# Build against the default SDK. Some Command Line Tools releases cannot build
# against the newest SDK they ship, so fall back to the other installed SDKs,
# newest first. Set SDK=/path/to/MacOSX.sdk to choose one.
build() { local opt=(); [[ -n "$1" ]] && opt=(-sdk "$1"); swiftc -O $opt -o altoque altoque.swift 2>/dev/null; }
if [[ -n "${SDK:-}" ]]; then
  swiftc -O -sdk "$SDK" -o altoque altoque.swift
elif ! build ""; then
  built=false
  dev="$(xcode-select -p)"
  sdks=("$dev"/SDKs/MacOSX[0-9]*.sdk(N) "$dev"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX[0-9]*.sdk(N))
  for sdk in $(print -l -- $sdks | sort -rV); do
    if build "$sdk"; then built=true; echo "Built with $sdk"; break; fi
  done
  $built || { echo "Build failed. Run: swiftc -O -o altoque altoque.swift"; exit 1; }
fi
codesign -s - -f -i "$LABEL" altoque

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents"
cp altoque "$BIN"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array><string>$BIN</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardErrorPath</key><string>/tmp/altoque.log</string>
</dict>
</plist>
PLIST

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Altoque is running. Press Cmd+Option+C."
echo
echo "To index everything without permission prompts, give $BIN Full Disk Access"
echo "(System Settings > Privacy & Security > Full Disk Access), then run:"
echo "  launchctl kickstart -k gui/$(id -u)/$LABEL"
