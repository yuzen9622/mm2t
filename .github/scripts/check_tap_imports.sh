#!/bin/bash
set -euo pipefail

# A strong reference aborts launch on Sonoma even if the device-specific path never runs.
imports=$(xcrun nm -arch all -uj "$1/Contents/MacOS/mm2t")
if [[ "$imports" == *'CATapDescriptionC9CoreAudioE18excludingProcesses9deviceUID6stream'* ]]; then
  echo "::error::mm2t imports CATapDescription.init(excludingProcesses:deviceUID:stream:), unavailable on macOS 14.2 and 14.5."
  exit 1
fi
