# callvault

Make your **iPhone Phone-app call recordings** searchable, diarized, clippable, and automatically backed up from the macOS terminal — 100% locally, with zero third-party dependencies.

iOS 18+ records phone calls directly into Apple Notes (`Call Recordings`), syncing them to your Mac via iCloud. Apple Notes gives you a flat list of audio attachments with no full-text search across calls, no CLI/agent access, no lossless excerpt clipping, and no automated off-device backup. `callvault` reads the local Apple Notes database (`NoteStore.sqlite`), transcribes calls on-device with Apple's Speech framework, labels speakers (`You` vs `Remote`) from the dual-track hardware recording, indexes everything in a local SQLite FTS5 database, and ships with a ready-to-install `launchd` job for nightly hands-free sync.

# Features

- **Direct Apple Notes Integration**: Reads iPhone call recordings synced to `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite` and resolves their `.m4a` / `.MOV` media files on disk.
- **On-Device Transcription**: Transcribes recordings locally using macOS `Speech` (`SFSpeechRecognizer`) with on-device Neural Engine recognition and multi-language support (`--lang`).
- **Dual-Track Speaker Diarization**: Uses the two-channel `.MOV` recording captured by iOS (Track 0 = local microphone, Track 1 = remote telephony) to label dialogue segments as `(You)` vs `(Remote)`.
- **FTS5 Full-Text Search**: Porter-stemmed SQLite FTS5 search (`~/.local/share/callvault/transcripts.sqlite`) across all call transcripts and timestamped segments.
- **Lossless Audio Clipping**: Extract `.m4a` excerpts by timestamp (`--start` / `--end` / `--duration`) or automatically around a spoken keyword (`--match "<word>" --pad <sec>`), using `ffmpeg` stream copy when installed or `AVAssetExportSession` passthrough.
- **Nightly Sync & Backup (`launchd`)**: One-command `sync` transcribes new calls, copies `.m4a` archives, and writes a consistent SQLite snapshot to Google Drive (or any `--backup-dir`). Includes a self-contained `launchd` template and installer script for continuous nightly runs.
- **Zero Third-Party Dependencies**: Pure Swift using only Apple system frameworks (`Foundation`, `SQLite3`, `Speech`, `AVFoundation`).

# Installation

Requires **macOS 14 (Sonoma) or later** and Xcode Command Line Tools (`xcode-select --install`).

## Quick Install (binary + nightly sync)

```sh
git clone https://github.com/levontumanyan/callvault.git
cd callvault
./install.sh
```

This compiles the release binary, installs it to `~/.local/bin/callvault`, and installs the nightly `launchd` sync job (pass `--no-launchd` for binary-only, `--prefix /usr/local/bin` for a custom directory, or `--uninstall` to remove both). Make sure `~/.local/bin` is on your `$PATH`.

## Manual build (Swift Package Manager)

```sh
swift build -c release
cp .build/release/callvault /usr/local/bin/callvault
```

Verify installation:

```sh
callvault --help
```

## Homebrew (coming soon)

A Homebrew formula is planned. Until then, build from source with `swift build -c release`.

# Usage Examples

```sh
# List recent call recordings (default: 10)
callvault
callvault list --today
callvault list --since 7d
callvault list --all --json

# Read metadata and timestamped/diarized transcript (auto-transcribe if not cached)
callvault read 622 -t
callvault read 622 --json

# Full-text search across all transcribed calls (with optional on-the-fly transcription)
callvault search "policy number"
callvault search "Amex" -t

# Transcribe a specific call or all unindexed calls
callvault transcribe 622 --lang en-US
callvault transcribe --all

# Cut lossless audio excerpts to ~/Downloads
callvault clip 622 --start 01:15 --end 02:30
callvault clip 622 --match "disclaimer" --pad 8

# Export, play, or reveal in Apple Notes
callvault export 622 --out ~/Downloads
callvault play 622
callvault open 622

# Transcribe new calls and back up audio + SQLite snapshot to Google Drive
callvault sync
callvault sync --backup-dir ~/Backups/callvault
```

# Automated Nightly Sync (`launchd`)

`callvault` includes a self-contained macOS `launchd` LaunchAgent template ([`launchd/com.callvault.sync.plist.template`](launchd/com.callvault.sync.plist.template)) and installer ([`scripts/install-launchd.sh`](scripts/install-launchd.sh)) so new iPhone recordings are transcribed and backed up automatically every night.

```sh
# Install nightly sync at 23:00 local time (auto-detects callvault binary and Google Drive)
./scripts/install-launchd.sh

# Or customize schedule / backup directory
./scripts/install-launchd.sh --hour 22 --minute 30 --backup-dir ~/Backups/callvault

# Trigger a manual test run immediately
launchctl kickstart -k "gui/$(id -u)/com.callvault.sync"

# Inspect sync logs
tail -f ~/.local/share/callvault/sync.log

# Uninstall the LaunchAgent
./scripts/install-launchd.sh --uninstall
```

## Optional InfluxDB Telemetry

If you track background job health in InfluxDB v2, create `~/.config/callvault/influx.env` (`chmod 600`) with:

```sh
INFLUX_URL=https://your-influx-host/api/v2/write
INFLUX_ORG=your-org
INFLUX_BUCKET=your-bucket
INFLUX_TOKEN=your-token
```

When present, `callvault sync` emits a `client_sync` heartbeat with call counts, archive size, and runtime; otherwise telemetry is silently skipped.

# Permissions & TCC Troubleshooting

Because `callvault` reads Apple Notes' protected container, invokes macOS Speech Recognition, and can open notes via AppleScript, macOS TCC (Transparency, Consent, and Control) permissions are the most common setup hurdle.

Grant permissions under **System Settings > Privacy & Security** to the **terminal app** running `callvault` interactively (e.g., Terminal, iTerm2, Ghostty, cmux, or your IDE) — and, if using the `launchd` nightly job, **directly to the `callvault` binary itself** (e.g., `/usr/local/bin/callvault`), because background LaunchAgents do not inherit terminal permissions:

1. **Full Disk Access** (required for reading `NoteStore.sqlite` and audio attachments)
   - Without it, `callvault` fails with `Error opening Notes database: authorization denied` (or `unable to open database file`) or returns `0` recordings.
   - Enable your terminal app (and `~/.local/bin/callvault` for `launchd` — press `Cmd+Shift+G` in the file picker to navigate to hidden `~/.local/bin`) under **System Settings > Privacy & Security > Full Disk Access**, then **fully quit and restart** the terminal.
   - After rebuilding/upgrading `callvault`, ad-hoc SwiftPM builds change binary signature and require re-toggling Full Disk Access. To avoid this permanently, run `./install.sh --create-cert` once to create a local `"CallVault Local"` Code Signing certificate in your login Keychain — future `./install.sh` runs auto-sign with it so Full Disk Access persists across upgrades.
2. **Files and Folders (Google Drive)** (required for `sync` when backing up to Google Drive)
   - First `sync` triggers a one-time macOS prompt: *"“callvault” wants to access files managed by “Google Drive”"* — click **Allow**.
3. **Speech Recognition** (required for `transcribe`, `read -t`, `search -t`, `sync`)
   - First transcription triggers a macOS permission prompt. If denied or running headlessly, enable your terminal / binary under **System Settings > Privacy & Security > Speech Recognition**.
   - Ensure on-device dictation/speech models are downloaded for your language in **System Settings > Keyboard > Dictation**.
4. **Automation -> Notes** (required only for `callvault open <id>`)
   - First run of `open` prompts to allow your terminal to control **Notes**. Manage under **System Settings > Privacy & Security > Automation**.
5. **iCloud Sync**: `callvault sync` automatically launches Apple Notes silently in the background (hidden, without stealing focus) if it isn't running, waits for `NoteStore.sqlite` to settle, and quits Notes afterward if `callvault` started it. Pass `--no-wake-notes` to disable this behavior.

# Data & Storage

- **Source (read-only)**: `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite`
- **Local transcript cache & FTS5 index**: `~/.local/share/callvault/transcripts.sqlite` (override with `CALLVAULT_DATA_DIR`)
- **Nightly sync log**: `~/.local/share/callvault/sync.log`
- **Backup destination**: Auto-detects `~/Library/CloudStorage/GoogleDrive-*/My Drive/callvault` (override with `--backup-dir` or `CALLVAULT_BACKUP_DIR`).

# License

MIT License — see [LICENSE](LICENSE).
