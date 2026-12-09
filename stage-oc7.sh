#!/bin/bash
# Back up the current ESP, then install oc7 as EFI/OC. One-line elevation prompt.
set -u

ESP="/Volumes/NO NAME"
OC7="/Users/adjira/Documents/efi modifikasi/oc7"
BAK="/Users/adjira/Documents/efi modifikasi/esp-backup-$(date +%Y%m%d-%H%M%S)"
KEY=":NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args"

diskutil mount disk0s1 >/dev/null 2>&1
[ -d "$ESP/EFI/OC" ] || { echo "ESP tidak ter-mount"; exit 1; }

echo "== backup ESP =="
mkdir -p "$BAK" && ditto "$ESP/EFI" "$BAK/EFI" || { echo "BACKUP FAILED - tidak memasang apa pun"; exit 1; }
echo "ok $(basename "$BAK") ($(du -sh "$BAK" | awk '{print $1}'))"

echo "== pasang oc7 =="
rm -rf "$ESP/EFI/OC" && ditto "$OC7" "$ESP/EFI/OC" || { echo "COPY FAILED - pulihkan dari $BAK"; exit 1; }
echo "ok EFI/OC"

echo "== verify =="
/usr/libexec/PlistBuddy -c "Print $KEY" "$ESP/EFI/OC/config.plist" | tr ' ' '\n' \
	| grep -E '^-v$|^amfi|^keepsyms' | tr '\n' ' '; echo
printf 'AMFIPresence: %s  %s\n' \
	"$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ESP/EFI/OC/Kexts/AMFIPresence.kext/Contents/Info.plist")" \
	"$(shasum -a 256 "$ESP/EFI/OC/Kexts/AMFIPresence.kext/Contents/MacOS/AMFIPresence" | cut -c1-16)"
plutil -lint "$ESP/EFI/OC/config.plist"
echo "EFI root: $(ls -1 "$ESP/EFI" | tr '\n' ' ')"
