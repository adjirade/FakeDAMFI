#!/bin/bash
# Verify that real third-party apps get TCC prompts/dialogs again.
#
#   ./verify-tcc.sh            # snapshot: what the daemon decides and what has been granted
#   ./verify-tcc.sh watch 60   # wait up to 60s for a prompt decision, then report
#
# Run it, then open the app you want to test (camera/microphone/screen recording) and press its
# "request access" action. The kext's job is to make tccd prompt instead of hard-denying.
set -u

say() { printf '%s\n' "$*"; }

db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"

decisions() {
	log show --last "${1:-3m}" --predicate 'process == "tccd"' 2>/dev/null \
		| grep -E "Prompting policy|Policy disallows prompt|Platform binary prompting" \
		| sed -E 's/^([0-9-]+ [0-9:.]+).*(Prompting policy|Policy disallows prompt|Platform binary prompting)(.*)$/\1 \2\3/' \
		| tail -12
}

grants() {
	sqlite3 "$db" \
		"select datetime(last_modified,'unixepoch','localtime'), service, client, auth_value, auth_reason
		 from access
		 where client not like '/tmp%' and client not like '/private/tmp%'
		 order by last_modified desc limit 8;" 2>/dev/null \
		| awk -F'|' '{printf "%s  %-28s %-45s auth=%s reason=%s\n", $1, $2, $3, $4, $5}'
}

say "== keputusan tccd =="
decisions 3m
say ""
say "== izin terakhir (app nyata) =="
grants
say ""
say "auth_value: 2=allow 0=deny   auth_reason: 2=user consent (dialog dijawab) 3=user set 4=system set"

if [ "${1:-}" = "watch" ]; then
	window="${2:-60}"
	say ""
	say "Menunggu ${window}s keputusan baru - buka app-nya sekarang dan minta akses."
	end=$((SECONDS + window))
	while [ $SECONDS -lt $end ]; do
		hit=$(log show --last 20s --predicate 'process == "tccd"' 2>/dev/null \
			| grep -E "Prompting policy|Policy disallows prompt" | tail -1)
		[ -n "$hit" ] && { say ""; say "baru: $hit"; break; }
		sleep 5
	done
	say ""
	say "== ringkas setelah tunggu =="
	decisions 2m
fi
