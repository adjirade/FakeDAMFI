#!/bin/bash
# Back up the current ESP, then install oc8 (AMFIPresence 1.6.3) as EFI/OC.
set -u

ESP="/Volumes/NO NAME"
SRC="/Users/adjira/Documents/efi modifikasi/oc8"
BAK="/Users/adjira/Documents/efi modifikasi/esp-backup-$(date +%Y%m%d-%H%M%S)"
KEY=":NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args"

diskutil mount disk0s1 >/dev/null 2>&1
[ -d "$ESP/EFI/OC" ] || { echo "ESP tidak ter-mount"; exit 1; }

echo "== backup ESP =="
mkdir -p "$BAK" && ditto "$ESP/EFI" "$BAK/EFI" || { echo "BACKUP FAILED"; exit 1; }
echo "ok $(basename "$BAK")"

echo "== pasang oc8 =="
rm -rf "$ESP/EFI/OC" && ditto "$SRC" "$ESP/EFI/OC" || { echo "COPY FAILED - pulihkan dari $BAK"; exit 1; }
echo "ok EFI/OC"

echo "== verify =="
/usr/libexec/PlistBuddy -c "Print $KEY" "$ESP/EFI/OC/config.plist" | tr ' ' '\n' \
	| grep -E '^-v$|^amfi|^keepsyms' | tr '\n' ' '; echo
printf 'AMFIPresence: %s %s\n' \
	"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ESP/EFI/OC/Kexts/AMFIPresence.kext/Contents/Info.plist")" \
	"$(shasum -a 256 "$ESP/EFI/OC/Kexts/AMFIPresence.kext/Contents/MacOS/AMFIPresence" | cut -c1-16)"
plutil -lint "$ESP/EFI/OC/config.plist"
