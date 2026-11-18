#!/bin/bash
# Runs integration_test/mac_dock_reopen_test.dart and plays the Dock click.
set -uo pipefail
TMP=~/Library/Containers/com.worldposta.cloudspace/Data/tmp
rm -f "$TMP/reopen_request"
flutter test integration_test/mac_dock_reopen_test.dart -d macos > /tmp/dock_reopen.log 2>&1 &
PID=$!
while kill -0 $PID 2>/dev/null; do
  if [ -e "$TMP/reopen_request" ]; then
    rm -f "$TMP/reopen_request"
    osascript -e 'tell application id "com.worldposta.cloudspace" to reopen' && echo "sent reopen"
  fi
  sleep 0.3
done
wait $PID; rc=$?
tail -3 /tmp/dock_reopen.log
exit $rc
