#!/bin/zsh
set -e
cd "${0:A:h}"
# Built outside Documents: iCloud attributes there break code signing.
APP="${APP:-$HOME/Applications/Meeting Recorder.app}"; A="$APP/Contents"; mkdir -p "$A/MacOS" "$A/Resources"; cp res/* "$A/Resources/"; cp Info.plist "$A/Info.plist"
swiftc -O -parse-as-library -swift-version 5 -target x86_64-apple-macosx15.0 src/*.swift -o "$A/MacOS/MeetingRecorder"
# SIGN: a keychain code-signing identity; one fixed identity keeps macOS permissions across rebuilds.
codesign --force --sign "${SIGN:-1E313127B09799AE15A989AC1B621336CC90190C}" "$APP"
echo built
