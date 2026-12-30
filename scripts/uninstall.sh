#!/bin/zsh
# Remove iOSAutoSigner's LaunchAgents (and, with flags, its binary / keychain item).
# Usage: ./scripts/uninstall.sh [--remove-binary] [--remove-keychain]
set -u
cd "${0:A:h:h}"

launchctl bootout gui/501/org.iosautosigner.helper 2>/dev/null || true
launchctl bootout gui/501/org.iosautosigner.helper.refresh-now 2>/dev/null || true
rm -f ~/Library/LaunchAgents/org.iosautosigner.helper.plist
rm -f ~/Library/LaunchAgents/org.iosautosigner.helper.refresh-now.plist

for arg in "$@"; do
  if [[ "$arg" == "--remove-binary" ]]; then
    rm -rf bin/iOSAutoSigner.app bin/ios-autosigner bin/ios-autosigner.tmp
    echo "binary removed."
  fi
  if [[ "$arg" == "--remove-keychain" ]]; then
    security delete-generic-password -a "you@example.com" -s "org.iosautosigner.helper.appleid" 2>/dev/null || true
    echo "keychain item removed."
  fi
done
echo "uninstalled."
