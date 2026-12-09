#!/bin/bash
# Experiment: does tccd's AllowPlatformBinaryPrompt preference change the prompt policy?
# User domain only, reversible with: defaults delete com.apple.TCC AllowPlatformBinaryPrompt
set -u

echo "== before =="
defaults read com.apple.TCC 2>&1 | head -5

defaults write com.apple.TCC AllowPlatformBinaryPrompt -bool true
echo "written: $(defaults read com.apple.TCC AllowPlatformBinaryPrompt 2>&1)"

if killall tccd 2>/dev/null; then echo "tccd (user) restarted"; else echo "tccd not running"; fi
sleep 2

echo "== trigger: AppleEvents request =="
osascript -e 'tell application "System Events" to get name of first process' 2>&1 | head -2
sleep 3

echo "== tccd log since trigger =="
log show --last 15s --predicate 'process == "tccd"' 2>/dev/null | grep -E "Platform binary prompting|CS_PLATFORM_BINARY|promptingPolicy" | tail -6

echo "== revert hint =="
echo "defaults delete com.apple.TCC AllowPlatformBinaryPrompt"
