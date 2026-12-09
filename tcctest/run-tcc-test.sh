#!/bin/bash
# Build a tiny ad-hoc .app that asks for camera access, launch it, then report what tccd decided.
# A fresh bundle identifier keeps the result independent of any earlier grant.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="/tmp/TCCPresenceTest.app"
ID="com.awesomenull.tccpresencetest"
RESULT="/tmp/tcc-result.txt"

rm -rf "$APP" "$RESULT"
mkdir -p "$APP/Contents/MacOS"

clang -fobjc-arc -framework Foundation -framework AVFoundation \
	-o "$APP/Contents/MacOS/TCCPresenceTest" "$HERE/tccprobe2.m" || exit 1

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleExecutable</key><string>TCCPresenceTest</string>
	<key>CFBundleIdentifier</key><string>$ID</string>
	<key>CFBundleName</key><string>TCCPresenceTest</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>NSCameraUsageDescription</key><string>Test whether the camera prompt appears.</string>
	<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST

codesign --force --sign - --identifier "$ID" "$APP" >/dev/null 2>&1 || { echo "codesign gagal"; exit 1; }

defaults write com.apple.TCC AllowPlatformBinaryPrompt -bool true 2>/dev/null
killall tccd 2>/dev/null
sleep 1
echo "== pref saat uji: sistem=$(defaults read /Library/Preferences/com.apple.TCC AllowPlatformBinaryPrompt 2>&1 | tail -1) user=$(defaults read com.apple.TCC AllowPlatformBinaryPrompt 2>&1 | tail -1) =="
echo "== launch (klik dialog kalau muncul) =="
open -a "$APP" 2>&1 || "$APP/Contents/MacOS/TCCPresenceTest" &

for _ in $(seq 1 45); do
	[ -s "$RESULT" ] && grep -q answered "$RESULT" && break
	sleep 1
done

echo "== hasil =="
cat "$RESULT" 2>/dev/null || echo "(belum ada hasil - app masih menunggu jawaban)"
echo "== entri TCC =="
sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" \
	"select service,client,auth_value,auth_reason from access where client like '%TCCPresenceTest%';" 2>&1 | tail -3
echo "== policy tccd untuk app ini =="
log show --last 60s --predicate 'process == "tccd"' 2>/dev/null \
	| grep -E "TCCPresenceTest|Platform binary prompting" | tail -4 | cut -c1-230
