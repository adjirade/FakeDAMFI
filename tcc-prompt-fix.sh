#!/bin/bash
# tccd's AllowPlatformBinaryPrompt: when set, tccd prompts instead of hard-denying a client that
# carries CS_PLATFORM_BINARY without an Apple signature - which is exactly what a third-party app
# looks like on a hackintosh booted with amfi=0x80.
#
#   sudo ./tcc-prompt-fix.sh apply    # set in the system + user domains, restart both tccd instances
#   sudo ./tcc-prompt-fix.sh remove   # delete the preference again
#   ./tcc-prompt-fix.sh status        # read-only: show current value in both domains
#
# The value lives in /Library/Preferences/com.apple.TCC.plist, so it survives reboots.
set -u

SYS="/Library/Preferences/com.apple.TCC"
USR="com.apple.TCC"

status() {
	printf 'system (%s): %s\n' "$SYS" "$(defaults read "$SYS" AllowPlatformBinaryPrompt 2>&1 | tail -1)"
	printf 'user   (%s): %s\n' "$USR" "$(defaults read "$USR" AllowPlatformBinaryPrompt 2>&1 | tail -1)"
}

case "${1:-status}" in
apply)
	if [ "$(id -u)" -ne 0 ]; then echo "butuh root: jalankan lewat elevation"; exit 1; fi
	defaults write "$SYS" AllowPlatformBinaryPrompt -bool true
	chown root:wheel "$SYS.plist" && chmod 644 "$SYS.plist"
	launchctl kickstart -k system/com.apple.tccd.system
	# The user instance is per-session; kickstarting it restarts every logged-in session's copy.
	launchctl kickstart -k "gui/$(id -u adjira)/com.apple.tccd" 2>/dev/null || true
	status
	;;
remove)
	if [ "$(id -u)" -ne 0 ]; then echo "butuh root: jalankan lewat elevation"; exit 1; fi
	defaults delete "$SYS" AllowPlatformBinaryPrompt 2>/dev/null
	launchctl kickstart -k system/com.apple.tccd.system
	launchctl kickstart -k "gui/$(id -u adjira)/com.apple.tccd" 2>/dev/null || true
	status
	;;
status) status ;;
*) echo "usage: $0 {apply|remove|status}"; exit 2 ;;
esac
