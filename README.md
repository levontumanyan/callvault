# callvault

Make your **iPhone Phone-app call recordings** searchable, diarized, clippable, and automatically backed up from the macOS terminal — 100% locally, with zero third-party dependencies.

iOS 18+ saves phone call recordings directly into Apple Notes (`Call Recordings`) and syncs them to your Mac via iCloud, but gives you no full-text search across calls, no CLI/agent access, no lossless excerpt clipping, and no automated off-device backup. `callvault` reads the local Apple Notes database (`NoteStore.sqlite`) — or a Google Drive / synced folder — transcribes calls on-device with Apple's Speech framework or a local `mlx-whisper` backend, labels speakers (`You` vs `Remote`) from the dual-track hardware recording, indexes everything in SQLite FTS5, and optionally runs a nightly `launchd` sync.

![callvault terminal demo](assets/demo.gif)

# Quick Start

Requires **macOS 14 (Sonoma) or later** and Xcode Command Line Tools (`xcode-select --install`).

1. **Install the CLI:**

**Via Homebrew (recommended for interactive CLI use):**

```sh
brew install levontumanyan/tap/callvault
```

**Or build from source (also supports nightly `launchd` sync):**

```sh
git clone https://github.com/levontumanyan/callvault.git
cd callvault
./install.sh
```

Building from source installs the release binary to `~/.local/bin/callvault` (add `~/.local/bin` to your `$PATH` if not already set; pass `--prefix /usr/local/bin` for a custom location).

2. **Grant Full Disk Access** *(skip if your terminal already has it)*:

Enable your terminal app (Terminal, iTerm2, Ghostty, cmux, etc.) under **System Settings > Privacy & Security > Full Disk Access**, then restart the terminal.

3. **Verify & list your calls:**

```sh
callvault
```

## Binary-Only vs. Nightly Sync (`--launchd`)

- **Default (`./install.sh`) — Binary only**
  - *Pros:* Zero background jobs or extra TCC permissions; run `callvault sync` manually whenever you want.
  - *Cons:* New calls aren't transcribed or backed up automatically.
- **Automated (`./install.sh --launchd`) — Binary + nightly `launchd` sync (23:00)**
  - *Pros:* Hands-free nightly transcription and optional backup (audio + SQLite snapshot) to any local or cloud-synced folder.
  - *Cons:* Background LaunchAgents don't inherit terminal permissions, so you must grant **Full Disk Access** (and **Speech Recognition**) directly to `~/.local/bin/callvault` — pass `--create-cert` once to keep Full Disk Access intact across upgrades.

Pass `--uninstall` to `./install.sh` to remove both the binary and the LaunchAgent.

## Manual Build (Swift Package Manager)

```sh
swift build -c release
cp .build/release/callvault ~/.local/bin/callvault
```

# Features

- **Direct Apple Notes Integration**: Reads iPhone call recordings synced to `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite` and resolves their `.m4a` / `.MOV` media files on disk.
- **Synced-Folder Source**: When Apple Notes isn't available (or `config source folder`), indexes `.m4a` / `.wav` / `.mp3` recordings from a configured folder (e.g. a Google Drive synced folder), pairing same-named `.MOV` files for dual-track speaker labels.
- **On-Device Transcription**: Transcribes recordings locally using macOS `Speech` (`SFSpeechRecognizer`) with Neural Engine recognition and multi-language support (`--lang`).
- **Local Whisper Engine**: `--engine mlx-whisper` runs `mlx_whisper` fully on-device — no server fallback, auto language detection, ideal for languages without an Apple on-device model (e.g. Russian).
- **Dual-Track Speaker Diarization**: Uses the two-channel `.MOV` recording captured by iOS (Track 0 = local microphone, Track 1 = remote telephony) to label segments as `(You)` vs `(Remote)`.
- **FTS5 Full-Text Search**: Porter-stemmed SQLite FTS5 search (`~/.local/share/callvault/transcripts.sqlite`) across all transcripts and timestamped segments.
- **Lossless Audio Clipping**: Extract `.m4a` excerpts by timestamp (`--start` / `--end` / `--duration`) or around a spoken keyword (`--match "<word>" --pad <sec>`), using `ffmpeg` stream copy when installed or `AVAssetExportSession` passthrough.
- **Nightly Sync & Backup (`launchd`)**: `sync` wakes Apple Notes silently for iCloud sync, transcribes new calls, and optionally copies `.m4a` archives + a consistent SQLite snapshot to any configured local or cloud drive folder; paired `.MOV` dual-track captures can be backed up opt-in (`config backup-mov true` or `sync --include-mov`).
- **Zero Third-Party Dependencies**: Pure Swift using only Apple system frameworks (`Foundation`, `AppKit`, `SQLite3`, `Speech`, `AVFoundation`).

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
callvault search "confirmation number" -t

# Cut lossless audio excerpts to ~/Downloads
callvault clip 622 --start 01:15 --end 02:30
callvault clip 622 --match "disclaimer" --pad 8

# Export, play, or reveal in Apple Notes
callvault export 622 --out ~/Downloads
callvault play 622
callvault open 622

# Transcribe a specific call or all unindexed calls
callvault transcribe 622 --lang en-US
callvault transcribe --all

# Transcribe with the local mlx-whisper engine (language auto-detected)
callvault transcribe 622 --engine mlx-whisper --lang ru
callvault transcribe --all --engine mlx-whisper

# Configure a persistent backup directory (local or cloud-synced folder)
callvault config backup-dir ~/Backups/callvault
callvault config

# Configure a synced-folder recording source (used when Notes is unavailable)
callvault config source-dir ~/Library/CloudStorage/GoogleDrive-<you>/My Drive/call_recordings

# Choose the recording source and transcription engine
callvault config source folder     # auto | notes | folder
callvault config engine mlx-whisper
callvault config lang ru

# Transcribe new calls and back up audio + SQLite snapshot
callvault sync
callvault sync --backup-dir ~/Backups/callvault
callvault sync --include-mov        # also back up paired .MOV captures (or: callvault config backup-mov true)
```

## Local Whisper Engine (`mlx-whisper`)

`--engine mlx-whisper` (or `config engine mlx-whisper`) requires the `mlx_whisper` binary on `PATH` or in `~/.local/bin`:

```sh
uv tool install mlx-whisper   # or: pipx install mlx-whisper
```

The first run downloads the model (~1.5 GB, `mlx-community/whisper-large-v3-turbo` by default) from Hugging Face; transcription itself runs fully on-device with no server fallback. Override with `CALLVAULT_MLX_WHISPER_BIN` and `CALLVAULT_WHISPER_MODEL`.

# Automated Nightly Sync (`launchd`)

`callvault` includes a self-contained macOS LaunchAgent template ([`launchd/com.callvault.sync.plist.template`](launchd/com.callvault.sync.plist.template)) and installer ([`scripts/install-launchd.sh`](scripts/install-launchd.sh)).

```sh
# Install binary + nightly sync at 23:00 (uses backup-dir from config.env if set)
./install.sh --launchd

# Or customize schedule / backup directory
./install.sh --launchd --hour 22 --minute 30 --backup-dir ~/Backups/callvault

# Trigger a manual test run immediately
launchctl kickstart -k "gui/$(id -u)/com.callvault.sync"

# Inspect sync logs
tail -f ~/.local/share/callvault/sync.log

# Uninstall the LaunchAgent only
./scripts/install-launchd.sh --uninstall
```

# Permissions & TCC Troubleshooting

Because `callvault` reads Apple Notes' protected container, invokes macOS Speech Recognition, and can open notes via AppleScript, macOS TCC permissions are the most common setup hurdle.

Grant permissions under **System Settings > Privacy & Security** to the **terminal app** running `callvault` interactively — and, if using `--launchd`, **directly to `~/.local/bin/callvault`**, because background LaunchAgents do not inherit terminal permissions:

1. **Full Disk Access** (required for reading `NoteStore.sqlite` and audio attachments)
   - Without it, `callvault` fails with `Error opening Notes database: authorization denied` (or `unable to open database file`) or returns `0` recordings.
   - Enable your terminal app (and `~/.local/bin/callvault` for `launchd` — press `Cmd+Shift+G` in the file picker to navigate to `~/.local/bin`) under **System Settings > Privacy & Security > Full Disk Access**, then **fully quit and restart** the terminal.
   - Ad-hoc SwiftPM builds change binary signature on rebuild and require re-toggling Full Disk Access. Run `./install.sh --create-cert` (or `./install.sh --launchd --create-cert`) once to create a local `"CallVault Local"` Code Signing certificate in your login Keychain so Full Disk Access persists across upgrades.
2. **Files and Folders (Cloud Drives)** (required for `sync` when backing up to a cloud-synced folder)
   - First `sync` to a cloud storage mount may trigger a one-time macOS prompt to allow access — click **Allow**.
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
- **Config file**: `~/.config/callvault/config.env` (keys: `backup-dir`, `backup-mov`, `source-dir`, `source`, `engine`, `lang` — set via `callvault config <key> <value>`)
- **Backup destination**: Configured via `callvault config backup-dir <dir>` (any local or cloud-synced folder), `CALLVAULT_BACKUP_DIR`, or `--backup-dir` (highest priority). If unset, `callvault sync` transcribes locally without backing up.

## Optional InfluxDB Telemetry

If you track background job health in InfluxDB v2, create `~/.config/callvault/influx.env` (`chmod 600`) with:

```sh
INFLUX_URL=https://your-influx-host/api/v2/write
INFLUX_ORG=your-org
INFLUX_BUCKET=your-bucket
INFLUX_TOKEN=your-token
# Optional host tag (defaults to your Mac's hostname)
INFLUX_HOST=macbook
```

When present, `callvault sync` emits a `client_sync` heartbeat with call counts, archive size, and runtime; otherwise telemetry is completely disabled and omitted from output.

# License

MIT License — see [LICENSE](LICENSE).
