#!/bin/bash
# Locate the boot kernel collection and list symbol names that decide the platform-binary tag.
# Read-only: writes one report file inside the project.
set -u

OUT="/Users/adjira/Documents/MY EFI/driver/fakedamfi/.kc-probe.txt"
KC=$(find /System/Volumes/Preboot -maxdepth 8 -name "kernelcache*" 2>/dev/null | head -1)
[ -n "$KC" ] || KC=$(find /System/Volumes/Preboot -maxdepth 8 -name "*.kc" 2>/dev/null | head -1)

{
	echo "KC=${KC:-tidak ditemukan}"
	if [ -n "$KC" ]; then
		ls -l "$KC"
		file "$KC"
		echo "--- simbol platform-binary / TCC ---"
		strings -a "$KC" | grep -E "platform_binary|PlatformBinary|TccEntitlement|tccEntitlement|enforceTCC|ConfigurationSettings" | sort -u | head -60
	fi
} > "$OUT" 2>&1
chmod 644 "$OUT"
cat "$OUT"
