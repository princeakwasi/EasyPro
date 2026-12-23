#!/bin/bash
# Double-click to build the app and the DMG. Everything printed is also saved to build_log.txt.
cd "$(dirname "$0")"
set -o pipefail
if ./build_dmg.sh 2>&1 | tee build_log.txt; then
    echo "BUILD OK" | tee -a build_log.txt
else
    echo "BUILD FAILED" | tee -a build_log.txt
fi
