# call-recordings

Make your **iPhone Phone-app call recordings** searchable, diarized, clippable, and backed up from the macOS terminal — 100% locally, with zero third-party dependencies.

iOS 18+ records phone calls directly into Apple Notes (`Call Recordings`), syncing them to your Mac via iCloud. Apple Notes gives you a flat list of audio attachments with no full-text search across calls, no CLI/agent access, no lossless excerpt clipping, and no automated off-device backup. `call-recordings` reads the local Apple Notes database (`NoteStore.sqlite`), transcribes calls on-device with Apple's Speech framework, labels speakers (`You` vs `Remote`) from the dual-track hardware recording, and indexes everything in a local SQLite FTS5 database.

# Features

- **Direct Apple Notes Integration**: Reads iPhone call recordings synced to `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite` and resolves their `.m4a` / `.MOV` media files on disk.
- **On-Device Transcription**: Transcribes recordings locally using macOS `Speech` (`SFSpeechRecognizer`) with on-device Neural Engine recognition and multi-language support (`--lang`).
- **Dual-Track Speaker Diarization**: Uses the two-channel `.MOV` recording captured by iOS (Track 0 = local microphone, Track 1 = remote telephony) to label dialogue segments as `(You)` vs `(Remote)`.
- **FTS5 Full-Text Search**: Porter-stemmed SQLite FTS5 search (`~/.local/share/call-recordings/transcripts.sqlite`) across all call transcripts and timestamped segments.
- **Lossless Audio Clipping**: Extract `.m4a` excerpts by timestamp (`--start` / `--end` / `--duration`) or automatically around a spoken keyword (`--match "<word>" --pad <sec>`), using `ffmpeg` stream copy when installed or `AVAssetExportSession` passthrough.
- **Sync & Google Drive Backup**: One-command `sync` transcribes new calls, copies `.m4a` archives, and writes a consistent SQLite snapshot to Google Drive (or any `--backup-dir`).
- **Zero Third-Party Dependencies**: Pure Swift using only Apple system frameworks (`Foundation`, `SQLite3`, `Speech`, `AVFoundation`).

# Installation

Requires **macOS 14 (Sonoma) or later** and Xcode Command Line Tools (`xcode-select --install`).

## Build from source (Swift Package Manager)

```sh
git clone https://github.com/levontumanyan/call-recordings.git
cd call-recordings
swift build -c release
cp .build/release/call-recordings /usr/local/bin/call-recordings
```

Verify installation:

```sh
call-recordings --help
```

## Homebrew (coming soon)

A Homebrew formula is planned. Until then, build from source with `swift build -c release`.

# Usage Examples

```sh
# List recent call recordings (default: 10)
call-recordings
call-recordings list --today
call-recordings list --since 7d
call-recordings list --all --json

# Read metadata and timestamped/diarized transcript (auto-transcribe if not cached)
call-recordings read 622 -t
call-recordings read 622 --json

# Full-text search across all transcribed calls (with optional on-the-fly transcription)
call-recordings search "policy number"
call-recordings search "Amex" -t

# Transcribe a specific call or all unindexed calls
call-recordings transcribe 622 --lang en-US
call-recordings transcribe --all

# Cut lossless audio excerpts to ~/Downloads
call-recordings clip 622 --start 01:15 --end 02:30
call-recordings clip 622 --match "disclaimer" --pad 8

# Export, play, or reveal in Apple Notes
call-recordings export 622 --out ~/Downloads
call-recordings play 622
call-recordings open 622

# Transcribe new calls and back up audio + SQLite snapshot to Google Drive
call-recordings sync
call-recordings sync --backup-dir ~/Backups/call-recordings
```

# Permissions & TCC Troubleshooting

Because `call-recordings` reads Apple Notes' protected container, invokes macOS Speech Recognition, and can open notes via AppleScript, macOS TCC (Transparency, Consent, and Control) permissions are the most common setup hurdle.

Grant permissions to the **terminal app** running `call-recordings` (e.g., Terminal, iTerm2, Ghostty, cmux, or your IDE) under **System Settings > Privacy & Security**:

1. **Full Disk Access** (required for reading `NoteStore.sqlite` and audio attachments)
   - Without it, `call-recordings` fails with `Error opening Notes database: unable to open database file` or returns `0` recordings.
   - Enable your terminal app under **System Settings > Privacy & Security > Full Disk Access**, then **fully quit and restart** the terminal.
2. **Speech Recognition** (required for `transcribe`, `read -t`, `search -t`, `sync`)
   - First transcription triggers a macOS permission prompt. If denied or running headlessly, enable your terminal under **System Settings > Privacy & Security > Speech Recognition**.
   - Ensure on-device dictation/speech models are downloaded for your language in **System Settings > Keyboard > Dictation**.
3. **Automation -> Notes** (required only for `call-recordings open <id>`)
   - First run of `open` prompts to allow your terminal to control **Notes**. Manage under **System Settings > Privacy & Security > Automation**.
4. **iCloud Sync**: Make sure Apple Notes is signed into iCloud and has finished downloading call recordings on your Mac (open the Notes app once if recent calls are missing).

# Data & Storage

- **Source (read-only)**: `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite`
- **Local transcript cache & FTS5 index**: `~/.local/share/call-recordings/transcripts.sqlite`
- **Backup destination**: Auto-detects `~/Library/CloudStorage/GoogleDrive-*/My Drive/call-recordings` (override with `--backup-dir` or `CALL_RECORDINGS_BACKUP_DIR`).

# License

MIT License — see [LICENSE](LICENSE).
