#!/bin/bash
# Build + install into oc8/mirrors + stage to the ESP, in one call.
set -u
D="/Users/adjira/Documents/MY EFI/driver/fakedamfi"
bash "$D/apply-build.sh" || exit 1
bash "$D/stage-oc8.sh" || exit 1
