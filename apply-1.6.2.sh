#!/bin/bash
# Build AMFIPresence 1.6.2 and install it into oc7 + the repo mirrors.
# Kept in one short script so the elevation prompt stays one line.
set -u

D="/Users/adjira/Documents/MY EFI/driver/fakedamfi"
OC7="/Users/adjira/Documents/efi modifikasi/oc7"
REPO="/Users/adjira/Documents/MY EFI/efi/oc"
BAK="/Users/adjira/Documents/MY EFI/efi-backup-latest/EFI/OC"

cd "$D" || exit 1

echo "== build =="
make 2>&1 | tail -2
BIN="$D/build/AMFIPresence.kext/Contents/MacOS/AMFIPresence"
[ -x "$BIN" ] || { echo "BUILD FAILED"; exit 1; }

NEW="$D/build/AMFIPresence.kext"
echo "== install =="
for t in "$OC7/Kexts/AMFIPresence.kext" "$REPO/Kexts/AMFIPresence.kext" "$BAK/Kexts/AMFIPresence.kext"; do
	[ -d "$(dirname "$t")" ] || continue
	rm -rf "$t" && ditto "$NEW" "$t" && echo "ok ${t#/Users/adjira/Documents/}"
done

echo "== verify =="
for k in "$NEW" "$OC7/Kexts/AMFIPresence.kext" "$REPO/Kexts/AMFIPresence.kext" "$BAK/Kexts/AMFIPresence.kext"; do
	printf '%s %s\n' \
		"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$k/Contents/Info.plist" 2>/dev/null)" \
		"$(shasum -a 256 "$k/Contents/MacOS/AMFIPresence" 2>/dev/null | cut -c1-16)"
done
echo "chk: strncpy=$(objdump -d "$BIN" | grep -c strncpy_chk) c159=$(objdump -d "$BIN" | grep -c '\$0x9f, %edx')"
codesign --verify --strict "$OC7/Kexts/AMFIPresence.kext" && echo "codesign: valid"
plutil -lint "$OC7/config.plist"
