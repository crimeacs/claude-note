# Personal Assistant

A Mac menu bar app that records your meetings and turns each one into a note.

1. **Record.** Your microphone and the meeting's audio go into two WAV files
   (ScreenCaptureKit, no virtual audio driver). It starts when you press Record (⇧⌘R), or on its
   own when a Google Meet, Zoom or Teams call is live (a meeting window is open and that app
   holds the mic). It starts after 10 s of a live call and stops 5 min after the call is gone.
   Auto-record only stops recordings it started itself.
2. **Live transcript.** Two ElevenLabs Scribe v2 Realtime sockets show what is being said,
   You and Them. Best effort only: the recording never depends on it.
3. **Final transcript.** After Stop, each channel goes through Scribe v2 with diarization. Silent
   stretches are dropped, and your mic's copy of the other side (no headphones) is removed.
4. **Summary.** `claude -p` on your Claude subscription (no API key) writes the title, summary,
   decisions, action items, open questions, topics and participants.
5. **Note.** One markdown file per meeting goes to `~/Documents/claude-notes/meetings/`
   (`type: meeting` frontmatter; qmd indexes it). A note you have edited is never overwritten.

Each stage saves its output in the recording folder and is never repeated. A failed stage retries
every minute while the app runs, backing off up to one hour. A recording whose app crashed is
recovered from its WAVs on the next launch. Audio is never deleted.

The meeting is named after the Google Calendar event happening now, read with the `gws` CLI and
its existing sign-in. A name you type wins.

## Install

```sh
bash Install.sh          # build, sign, install to /Applications, open
personal-assistant configure-elevenlabs   # or Settings › Transcription
personal-assistant check
```

On the first Record, macOS asks for Screen & System Audio Recording and Microphone. The app is
signed with a stable local identity ("Personal Assistant Local Signing"), so those permissions
survive rebuilds. It opens at login (hidden in the menu bar). Turn that off in Settings.

## Where things are

| What | Where |
|---|---|
| Recordings (audio, transcripts, summary.json) | `~/Documents/Personal Assistant/recordings/<date>-<name>-<uuid>/` |
| Notes | `~/Documents/claude-notes/meetings/` (Settings › Notes folder) |
| App log | `~/Library/Logs/Personal Assistant/app.log`; per recording: `capture.log` |
| ElevenLabs key | Keychain, service `personal.assistant.elevenlabs` |

## CLI

```sh
personal-assistant list
personal-assistant process [<folder>]                  # finish pending recordings now
personal-assistant redo <folder> summary|transcript
```

`PERSONAL_ASSISTANT_RECORDINGS` and `PERSONAL_ASSISTANT_NOTES` override the two folders (for tests).

## Develop

`swift build`, `swift test` (Swift Testing; Command Line Tools are enough), `bash Install.sh`.
`Sources/PersonalAssistant/Core` holds capture, transcription, detection, calendar, summary and
pipeline code; `App` holds the SwiftUI app. `swift scripts/make-icon.swift Resources` redraws the icon.
