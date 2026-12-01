# Meeting Recorder

A Mac app that joins your Google Meet calls as you, records the video, the call's audio and your microphone, and makes a timestamped transcript. Everything is stored and transcribed on your Mac. Meetings are filed into projects (folders).

## Features
- Join a Meet link, record an already-open Meet window, or auto-join calls from your calendar after a 45-second countdown.
- Separate tracks for you and the others, so the transcript labels "You" and "Others".
- When Meet shows you as muted, your mic is replaced with silence; if mute can't be read, your mic is recorded.
- Projects: pick one before or during a call; each Meet link remembers its project.
- Library with video player, clickable transcript, editing, speaker names, notes, search, and export to text, Word or PDF.
- A read-only MCP server so Claude Code can list, search and read meetings by project.

## Requirements
- macOS 15 or later, Google Chrome, Xcode Command Line Tools (Swift).
- `ffmpeg`, `ffprobe` and `whisper-cli` (whisper.cpp) in `~/.local/bin`.
- Whisper model `ggml-small.bin` in `models/`:

```bash
mkdir -p models && curl -L -o models/ggml-small.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
```

## Build
```bash
./build.sh
```
This installs `~/Applications/Meeting Recorder.app`. Set `SIGN` to your own code-signing identity, or `SIGN=-` for ad-hoc signing (macOS will then forget permissions after every rebuild). Keep this folder in `~/Documents/Appitup/Meeting Recorder`, where the app looks for `transcribe.py`.

On first run, allow Screen Recording, Microphone, Accessibility and Calendar in the app's Settings. Recordings go to `~/Documents/Appitup/Meetings` unless you choose another folder.

## Files per meeting
`recording.mov` (raw, separate tracks, never deleted automatically), `video.mp4`, `audio.m4a`, `transcript.json`, `transcript.md`, `transcript.srt`, plus `notes.md` and `meeting.json` once you add notes or rename things.

## MCP server
```bash
claude mcp add meeting-recorder -- /usr/bin/python3 "$PWD/mcp/server.py"
```
Tools: `list_projects`, `list_meetings`, `get_meeting`, `get_transcript`, `search_meetings`, `get_frame`. It is read-only, uses no network, and refuses paths outside the save folder. Transcript text it returns is sent to Claude.

## Limits
- Google Meet in English, in Chrome. Not Zoom or Teams.
- Speakers are "You" and "Others", not individual names.
- Tell everyone they are being recorded; the app has a ready-made notice.

## Code
- `src/Recorder.swift`: ScreenCaptureKit capture to a crash-tolerant `.mov`.
- `src/Meet.swift`: opening Meet, finding its window, reading its buttons.
- `src/Controller.swift`: calendar, joining, recording, transcription queue, permissions.
- `src/Library.swift`: meetings, projects, transcript editing and export.
- `src/App.swift`: SwiftUI interface.
- `transcribe.py`: mixes tracks and transcribes with whisper.cpp.
- `mcp/server.py`: MCP server, Python standard library only.

## License
Code: MIT, see `LICENSE`. The appitup logo (`res/icon.png`, `res/AppIcon.icns`) is not covered: all rights reserved. The Bricolage Grotesque font is under the SIL Open Font License (`res/Bricolage-OFL.txt`).
