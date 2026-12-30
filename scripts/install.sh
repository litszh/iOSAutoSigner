#!/bin/zsh
# Build + install iOSAutoSigner (binary + both LaunchAgents) on the mini.
# Run on the mini:  cd ~/code/iOSAutoSigner && ./scripts/install.sh
set -euo pipefail
cd "${0:A:h:h}"

make

mkdir -p ~/Library/LaunchAgents
cp launchd/org.iosautosigner.helper.plist ~/Library/LaunchAgents/org.iosautosigner.helper.plist
cp launchd/org.iosautosigner.helper.refresh-now.plist ~/Library/LaunchAgents/org.iosautosigner.helper.refresh-now.plist

launchctl bootout gui/501/org.iosautosigner.helper 2>/dev/null || true
launchctl bootout gui/501/org.iosautosigner.helper.refresh-now 2>/dev/null || true
launchctl bootstrap gui/501 ~/Library/LaunchAgents/org.iosautosigner.helper.plist
launchctl bootstrap gui/501 ~/Library/LaunchAgents/org.iosautosigner.helper.refresh-now.plist

echo "installed. Kicking off one watch tick now:"
launchctl kickstart gui/501/org.iosautosigner.helper
echo "Check the log: tail -40 ~/Library/Logs/ios-autosigner.log"
