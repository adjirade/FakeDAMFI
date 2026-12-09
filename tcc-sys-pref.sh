#!/bin/bash
# Experiment (system side): tccd's AllowPlatformBinaryPrompt lives in the root preference domain.
# Reversible with: defaults delete /Library/Preferences/com.apple.TCC AllowPlatformBinaryPrompt
set -u

P="/Library/Preferences/com.apple.TCC"
echo "== before =="
defaults read "$P" AllowPlatformBinaryPrompt 2>&1 | head -2

defaults write "$P" AllowPlatformBinaryPrompt -bool true
chown root:wheel "$P.plist" 2>/dev/null
chmod 644 "$P.plist" 2>/dev/null
echo "after: $(defaults read "$P" AllowPlatformBinaryPrompt 2>&1)"

if launchctl kickstart -k system/com.apple.tccd.system 2>&1; then
	echo "system tccd restarted"
else
	echo "kickstart gagal, coba killall"
	killall tccd 2>/dev/null
fi
sleep 2
ps -Ao pid,user,comm | grep -E "tccd" | head -4
