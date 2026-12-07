#!/bin/sh
set -e
plist="@PREFIX@/Library/LaunchDaemons/com.shortcutdock.plus.daemon.plist"
if [ -f "$plist" ]; then
    launchctl bootout system "$plist" >/dev/null 2>&1 || true
fi
exit 0
