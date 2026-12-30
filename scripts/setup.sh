#!/bin/zsh
# One-time setup for iOSAutoSigner. Jun runs this ON the mini, in a Terminal.
# It stores the Apple ID password in a dedicated login-keychain item
# (service org.iosautosigner.helper.appleid, account you@example.com),
# trusted to the iOSAutoSigner binary only (-T). The password is never
# written to a file, a log, or chat. Delete it any time with:
#   security delete-generic-password -a you@example.com -s org.iosautosigner.helper.appleid
#
# The helper reads the password through the native Security framework, so
# it is the ONLY trusted application for this item: /usr/bin/security and
# every other program are not trusted and cannot read it silently.
# Rebuilds do not break reads: trust is by binary path, verified 2026-11-22.
set -u

BIN="${0:A:h:h}/bin/iOSAutoSigner.app/Contents/MacOS/ios-autosigner"
SERVICE="org.iosautosigner.helper.appleid"
ACCOUNT="${IOSAUTOSIGNER_APPLE_ID:?set IOSAUTOSIGNER_APPLE_ID}"

if [[ ! -x "$BIN" ]]; then
  echo "ERROR: helper binary not found at $BIN"
  echo "Build + install first: cd ~/code/iOSAutoSigner && ./scripts/install.sh"
  exit 1
fi

echo "iOSAutoSigner one-time setup"
echo "This stores your Apple ID password ($ACCOUNT) in the login keychain."
echo "Only the iOSAutoSigner binary can read it without asking you."
echo
printf "Apple ID password for %s: " "$ACCOUNT"
read -s PASSWORD
echo
if [[ -z "${PASSWORD:-}" ]]; then
  echo "Empty password, aborting."
  exit 1
fi
# Delete first: updating (-U) keeps the old trusted-app list, so the only
# way to drop /usr/bin/security from the trust list is delete + re-add.
security delete-generic-password -a "$ACCOUNT" -s "$SERVICE" 2>/dev/null || true
security add-generic-password -a "$ACCOUNT" -s "$SERVICE" -w "$PASSWORD" -T "$BIN"
PASSWORD=""
echo "Stored. Verifying the item is readable (password not printed)..."
if "$BIN" status 2>/dev/null | grep -q "Keychain item: present"; then
  echo "OK: keychain item is present and readable by the helper."
else
  echo "WARNING: the helper could not read the item back. Check Keychain Access."
fi
echo
echo "Next steps (one time):"
echo "  1. Grant Accessibility: System Settings > Privacy & Security >"
echo "     Accessibility > add $BIN and turn it on."
echo "  2. Sign into Xcode once manually (the app is dead until then):"
echo "     Xcode > Settings > Accounts > + > $ACCOUNT"
echo "     After that, iOSAutoSigner takes over and you never do this again."
echo "  3. Optional: run a forced refresh to prove it end to end:"
echo "     launchctl kickstart gui/501/org.iosautosigner.helper.refresh-now"
echo "     then check: tail -40 ~/Library/Logs/ios-autosigner.log"
