#!/bin/sh
set -e
# 1.3.22 put the provider where CCSupport does not look; drop that copy.
rm -rf "@PREFIX@/Library/Application Support/CCSupport/ShortcutProvider.bundle"
# 1.3.25 is the single-tile build again: remove the seven-slot provider.
rm -rf "@PREFIX@/Library/ControlCenter/CCSupport_Providers/ShortcutProvider.bundle"
plist="@PREFIX@/Library/LaunchDaemons/com.shortcutdock.plus.daemon.plist"
if [ -f "$plist" ]; then
    launchctl bootout system "$plist" >/dev/null 2>&1 || true
    launchctl bootstrap system "$plist" >/dev/null 2>&1 || true
fi
exit 0
