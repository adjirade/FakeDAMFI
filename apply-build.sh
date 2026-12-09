#!/bin/bash
# Build AMFIPresence and install it into oc8 + the repo mirrors. One-line elevation prompt.
set -u

D="/Users/adjira/Documents/MY EFI/driver/fakedamfi"
TARGETS=(
	"/Users/adjira/Documents/efi modifikasi/oc8/Kexts/AMFIPresence.kext"
	"/Users/adjira/Documents/MY EFI/efi/oc/Kexts/AMFIPresence.kext"
	"/Users/adjira/Documents/MY EFI/efi-backup-latest/EFI/OC/Kexts/AMFIPresence.kext"
)

cd "$D" || exit 1

echo "== build =="
make 2>&1 | tail -2
BIN="$D/build/AMFIPresence.kext/Contents/MacOS/AMFIPresence"
[ -x "$BIN" ] || { echo "BUILD FAILED"; exit 1; }

NEW="$D/build/AMFIPresence.kext"
echo "== install =="
for t in "${TARGETS[@]}"; do
	[ -d "$(dirname "$t")" ] || continue
	rm -rf "$t" && ditto "$NEW" "$t" && echo "ok ${t#/Users/adjira/Documents/}"
done

echo "== verify =="
for k in "$NEW" "${TARGETS[0]}"; do
	printf '%s %s\n' \
		"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$k/Contents/Info.plist" 2>/dev/null)" \
		"$(shasum -a 256 "$k/Contents/MacOS/AMFIPresence" 2>/dev/null | cut -c1-16)"
done
echo "chk: strncpy=$(objdump -d "$BIN" | grep -c strncpy_chk) c159=$(objdump -d "$BIN" | grep -c '\$0x9f, %edx')"
codesign --verify --strict "${TARGETS[0]}" && echo "codesign: valid"
plutil -lint "/Users/adjira/Documents/efi modifikasi/oc8/config.plist"
