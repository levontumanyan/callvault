import Foundation
import AppKit
import SQLite3
import Speech
import AVFoundation
import CryptoKit
import Dispatch

// ============================================================================
// callvault: CLI to list, inspect, transcribe, search, clip, and backup
// iPhone call recordings from Apple Notes.
// Features: FTS5 Porter search, Dual-Track Speaker Diarization, Audio Clipping
// ============================================================================

public struct TranscriptSegment {
	public let startTime: Double
	public let endTime: Double
	public let speaker: String
	public let text: String
}

public struct CallRecord {
	public let id: Int64
	public let noteId: Int64
	public let noteUUID: String
	public let title: String
	public let createdAt: Date
	public let modifiedAt: Date
	public let mediaUUID: String?
	public let movUUID: String?
	public var localAudioPath: String?
	public var localMovPath: String?
	public var durationSeconds: Double?
	public var transcript: String?
}

enum DateFilter {
	case none
	case today
	case yesterday
	case sinceDays(Int)
}

public enum SourceMode: String {
	case auto
	case notes
	case folder
}

// MARK: - Paths & Helpers

let appName = "callvault"
let appVersion = "0.1.2"
let notesBaseDir: String = {
	let raw = ProcessInfo.processInfo.environment["CALLVAULT_NOTES_DIR"] ?? "~/Library/Group Containers/group.com.apple.notes"
	return (raw as NSString).expandingTildeInPath
}()
let notesDBPath = (notesBaseDir as NSString).appendingPathComponent("NoteStore.sqlite")

let cacheDir: String = {
	let raw = ProcessInfo.processInfo.environment["CALLVAULT_DATA_DIR"] ?? "~/.local/share/\(appName)"
	let path = (raw as NSString).expandingTildeInPath
	try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
	return path
}()
let transcriptDBPath = (cacheDir as NSString).appendingPathComponent("transcripts.sqlite")
let configDir: String = {
	let raw = ProcessInfo.processInfo.environment["CALLVAULT_CONFIG_DIR"] ?? "~/.config/\(appName)"
	return (raw as NSString).expandingTildeInPath
}()
let configEnvPath = (configDir as NSString).appendingPathComponent("config.env")
let influxEnvPath = (configDir as NSString).appendingPathComponent("influx.env")

func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
	if let ptr = sqlite3_column_text(stmt, index) {
		return String(cString: ptr)
	}
	return ""
}

func columnTextOpt(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
	if let ptr = sqlite3_column_text(stmt, index) {
		let s = String(cString: ptr)
		return s.isEmpty ? nil : s
	}
	return nil
}

func formatTime(_ sec: Double) -> String {
	let total = max(0, Int(sec.rounded()))
	let m = total / 60
	let s = total % 60
	return String(format: "%02d:%02d", m, s)
}

func parseTime(_ str: String) -> Double? {
	if let sec = Double(str) { return sec }
	let parts = str.split(separator: ":").map { Double($0) ?? 0 }
	if parts.count == 2 {
		return parts[0] * 60 + parts[1]
	} else if parts.count == 3 {
		return parts[0] * 3600 + parts[1] * 60 + parts[2]
	}
	return nil
}

public func loadEnvFile(at path: String) -> [String: String] {
	guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
		return [:]
	}
	var values: [String: String] = [:]
	for rawLine in contents.components(separatedBy: .newlines) {
		let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
		if line.isEmpty || line.hasPrefix("#") { continue }
		if let eqIdx = line.firstIndex(of: "=") {
			let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
			var val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
			if val.count >= 2 && ((val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'"))) {
				val = String(val.dropFirst().dropLast())
			}
			values[key] = val
		}
	}
	return values
}

func saveConfigEnv(_ values: [String: String]) throws {
	try FileManager.default.createDirectory(atPath: configDir, withIntermediateDirectories: true, attributes: nil)
	let lines = values.keys.sorted().map { "\($0)=\(values[$0] ?? "")" }
	let body = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
	try body.write(toFile: configEnvPath, atomically: true, encoding: .utf8)
}

func resolveDefaultBackupDir() -> String? {
	if let env = ProcessInfo.processInfo.environment["CALLVAULT_BACKUP_DIR"], !env.isEmpty {
		return (env as NSString).expandingTildeInPath
	}
	let cfg = loadEnvFile(at: configEnvPath)
	if let configured = cfg["CALLVAULT_BACKUP_DIR"], !configured.isEmpty {
		return (configured as NSString).expandingTildeInPath
	}
	return nil
}

public func normalizeBoolValue(_ raw: String) -> Bool? {
	switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
	case "true", "1", "yes", "on": return true
	case "false", "0", "no", "off": return false
	default: return nil
	}
}

func resolveBackupMov() -> Bool {
	resolveBackupMov(env: ProcessInfo.processInfo.environment, configPath: configEnvPath)
}

public func resolveBackupMov(env: [String: String], configPath: String) -> Bool {
	if let raw = env["CALLVAULT_BACKUP_MOV"], !raw.isEmpty {
		return normalizeBoolValue(raw) ?? false
	}
	let cfg = loadEnvFile(at: configPath)
	if let raw = cfg["CALLVAULT_BACKUP_MOV"], !raw.isEmpty {
		return normalizeBoolValue(raw) ?? false
	}
	return false
}

func resolveDefaultSourceDir() -> String? {
	resolveDefaultSourceDir(env: ProcessInfo.processInfo.environment, configPath: configEnvPath)
}

public func resolveDefaultSourceDir(env: [String: String], configPath: String) -> String? {
	if let raw = env["CALLVAULT_SOURCE_DIR"], !raw.isEmpty {
		return (raw as NSString).expandingTildeInPath
	}
	let cfg = loadEnvFile(at: configPath)
	if let configured = cfg["CALLVAULT_SOURCE_DIR"], !configured.isEmpty {
		return (configured as NSString).expandingTildeInPath
	}
	return nil
}

func resolveSourceMode() -> SourceMode {
	resolveSourceMode(env: ProcessInfo.processInfo.environment, configPath: configEnvPath)
}

public func resolveSourceMode(env: [String: String], configPath: String) -> SourceMode {
	if let raw = env["CALLVAULT_SOURCE"], let mode = SourceMode(rawValue: raw.lowercased()) {
		return mode
	}
	let cfg = loadEnvFile(at: configPath)
	if let raw = cfg["CALLVAULT_SOURCE"], let mode = SourceMode(rawValue: raw.lowercased()) {
		return mode
	}
	return .auto
}

func resolveDefaultEngine() -> String {
	resolveDefaultEngine(env: ProcessInfo.processInfo.environment, configPath: configEnvPath)
}

public func resolveDefaultEngine(env: [String: String], configPath: String) -> String {
	if let raw = env["CALLVAULT_ENGINE"], !raw.isEmpty {
		return raw
	}
	let cfg = loadEnvFile(at: configPath)
	if let raw = cfg["CALLVAULT_ENGINE"], !raw.isEmpty {
		return raw
	}
	return "apple"
}

public func normalizeEngineName(_ raw: String) -> String? {
	let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
	return (value == "apple" || value == "mlx-whisper") ? value : nil
}

func resolveDefaultLanguage() -> String? {
	resolveDefaultLanguage(env: ProcessInfo.processInfo.environment, configPath: configEnvPath)
}

public func resolveDefaultLanguage(env: [String: String], configPath: String) -> String? {
	if let raw = env["CALLVAULT_LANG"], !raw.isEmpty {
		return raw
	}
	let cfg = loadEnvFile(at: configPath)
	if let raw = cfg["CALLVAULT_LANG"], !raw.isEmpty {
		return raw
	}
	return nil
}

func handleConfig(args: [String]) {
	if args.count <= 2 {
		let envVal = ProcessInfo.processInfo.environment["CALLVAULT_BACKUP_DIR"]
		let cfg = loadEnvFile(at: configEnvPath)
		let fileVal = cfg["CALLVAULT_BACKUP_DIR"]
		print("Config file: \(configEnvPath)")
		if let envVal = envVal, !envVal.isEmpty {
			print("backup-dir:  \((envVal as NSString).expandingTildeInPath) (from CALLVAULT_BACKUP_DIR env)")
		} else if let fileVal = fileVal, !fileVal.isEmpty {
			print("backup-dir:  \((fileVal as NSString).expandingTildeInPath)")
		} else {
			print("backup-dir:  (not set)")
		}
		if let src = resolveDefaultSourceDir() {
			print("source-dir:  \(src)")
		} else {
			print("source-dir:  (not set)")
		}
		print("source:      \(resolveSourceMode().rawValue)")
		print("engine:      \(resolveDefaultEngine())")
		if let lang = resolveDefaultLanguage() {
			print("lang:        \(lang)")
		} else {
			print("lang:        (not set)")
		}
		print("backup-mov:  \(resolveBackupMov() ? "true" : "false")")
		return
	}

	let key = args[2]
	let envKeys = [
		"backup-dir": "CALLVAULT_BACKUP_DIR",
		"backup-mov": "CALLVAULT_BACKUP_MOV",
		"source-dir": "CALLVAULT_SOURCE_DIR",
		"source": "CALLVAULT_SOURCE",
		"engine": "CALLVAULT_ENGINE",
		"lang": "CALLVAULT_LANG"
	]
	guard let envKey = envKeys[key] else {
		fputs("Unknown config key: '\(key)'. Supported keys: backup-dir, backup-mov, source-dir, source, engine, lang\n", stderr)
		exit(1)
	}
	let resolver: () -> String? = {
		switch key {
		case "backup-dir": return resolveDefaultBackupDir()
		case "backup-mov": return resolveBackupMov() ? "true" : "false"
		case "source-dir": return resolveDefaultSourceDir()
		case "source": return resolveSourceMode().rawValue
		case "engine": return resolveDefaultEngine()
		default: return resolveDefaultLanguage()
		}
	}

	if args.count == 3 {
		if let value = resolver() {
			print(value)
		} else {
			print("(not set)")
		}
		return
	}

	var cfg = loadEnvFile(at: configEnvPath)
	let val = args[3]
	if val == "--unset" {
		cfg.removeValue(forKey: envKey)
		do {
			try saveConfigEnv(cfg)
			print("Unset \(key) in \(configEnvPath)")
		} catch {
			fputs("Error writing \(configEnvPath): \(error.localizedDescription)\n", stderr)
			exit(1)
		}
		return
	}

	let storedValue: String
	switch key {
	case "source":
		guard let mode = SourceMode(rawValue: val.lowercased()) else {
			fputs("Error: invalid source '\(val)'. Expected one of: auto, notes, folder.\n", stderr)
			exit(1)
		}
		storedValue = mode.rawValue
	case "engine":
		guard let engine = normalizeEngineName(val) else {
			fputs("Error: invalid engine '\(val)'. Expected one of: apple, mlx-whisper.\n", stderr)
			exit(1)
		}
		storedValue = engine
	case "lang":
		storedValue = val.trimmingCharacters(in: .whitespacesAndNewlines)
	case "backup-mov":
		guard let enabled = normalizeBoolValue(val) else {
			fputs("Error: invalid backup-mov value '\(val)'. Expected true or false.\n", stderr)
			exit(1)
		}
		storedValue = enabled ? "true" : "false"
	case "backup-dir", "source-dir":
		storedValue = (val as NSString).expandingTildeInPath
	default:
		storedValue = val
	}
	cfg[envKey] = storedValue
	do {
		try saveConfigEnv(cfg)
		print("Set \(key) to \(storedValue) in \(configEnvPath)")
	} catch {
		fputs("Error writing \(configEnvPath): \(error.localizedDescription)\n", stderr)
		exit(1)
	}
}

// MARK: - Database Setup

func ensureLocalDatabase() {
	if !FileManager.default.fileExists(atPath: transcriptDBPath) {
		if let backupBase = resolveDefaultBackupDir() {
			let remoteDB = (backupBase as NSString).appendingPathComponent("transcripts.sqlite")
			if FileManager.default.fileExists(atPath: remoteDB) {
				try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true, attributes: nil)
				if (try? FileManager.default.copyItem(atPath: remoteDB, toPath: transcriptDBPath)) != nil {
					print("Restored call database snapshot from backup.")
				}
			}
		}
	}
}

func getNotesDB(path: String = notesDBPath) -> OpaquePointer? {
	guard FileManager.default.fileExists(atPath: path) else {
		fputs("Error: Apple Notes database not found at \(path)\n", stderr)
		return nil
	}
	var db: OpaquePointer?
	if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
		let errMsg = db != nil ? String(cString: sqlite3_errmsg(db)) : "Unknown error"
		fputs("Error opening Notes database: \(errMsg)\n", stderr)
		fputs("Hint: Grant Full Disk Access to your terminal (or the callvault binary for launchd) in System Settings > Privacy & Security > Full Disk Access, then restart it.\n", stderr)
		return nil
	}
	return db
}

func getTranscriptDB() -> OpaquePointer? {
	var db: OpaquePointer?
	if sqlite3_open(transcriptDBPath, &db) != SQLITE_OK {
		return nil
	}
	let createSQL = """
	CREATE TABLE IF NOT EXISTS transcripts (
		note_id INTEGER PRIMARY KEY,
		note_uuid TEXT,
		media_uuid TEXT,
		title TEXT,
		date_str TEXT,
		duration REAL,
		transcript TEXT,
		language TEXT,
		created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
	);
	CREATE TABLE IF NOT EXISTS transcript_segments (
		note_id INTEGER,
		start_time REAL,
		end_time REAL,
		speaker TEXT,
		text TEXT
	);
	CREATE INDEX IF NOT EXISTS idx_transcripts_title ON transcripts(title);
	CREATE INDEX IF NOT EXISTS idx_transcripts_uuid ON transcripts(note_uuid);
	CREATE INDEX IF NOT EXISTS idx_segments_note ON transcript_segments(note_id);
	CREATE INDEX IF NOT EXISTS idx_segments_time ON transcript_segments(start_time);

	CREATE VIRTUAL TABLE IF NOT EXISTS transcripts_fts USING fts5(
		note_id UNINDEXED,
		title,
		transcript,
		tokenize='porter unicode61'
	);
	CREATE VIRTUAL TABLE IF NOT EXISTS transcript_segments_fts USING fts5(
		note_id UNINDEXED,
		start_time UNINDEXED,
		end_time UNINDEXED,
		speaker UNINDEXED,
		text,
		tokenize='porter unicode61'
	);
	"""
	sqlite3_exec(db, createSQL, nil, nil, nil)

	// Migrate pre-language databases; harmless if the column already exists.
	sqlite3_exec(db, "ALTER TABLE transcripts ADD COLUMN language TEXT;", nil, nil, nil)

	// One-time backfill of FTS5 if newly created
	let backfillSQL = """
	INSERT INTO transcripts_fts (note_id, title, transcript)
	SELECT note_id, title, transcript FROM transcripts
	WHERE note_id NOT IN (SELECT note_id FROM transcripts_fts);

	INSERT INTO transcript_segments_fts (note_id, start_time, end_time, speaker, text)
	SELECT note_id, start_time, end_time, speaker, text FROM transcript_segments
	WHERE note_id NOT IN (SELECT note_id FROM transcript_segments_fts);
	"""
	sqlite3_exec(db, backfillSQL, nil, nil, nil)

	return db
}

func sanitizeFtsQuery(_ raw: String) -> String {
	let tokens = raw.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
	if tokens.isEmpty { return "\"\(raw.replacingOccurrences(of: "\"", with: ""))\"" }
	return tokens.map { "\"\($0)\"" }.joined(separator: " ")
}

func migrateLegacyTranscriptId(db: OpaquePointer?, oldId: Int64, newId: Int64) {
	guard oldId != newId else { return }
	sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
	let updates = [
		"UPDATE transcripts SET note_id = ? WHERE note_id = ?;",
		"UPDATE transcript_segments SET note_id = ? WHERE note_id = ?;",
		"UPDATE transcripts_fts SET note_id = ? WHERE note_id = ?;",
		"UPDATE transcript_segments_fts SET note_id = ? WHERE note_id = ?;"
	]
	var ok = true
	for sql in updates {
		var stmt: OpaquePointer?
		if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
			sqlite3_bind_int64(stmt, 1, newId)
			sqlite3_bind_int64(stmt, 2, oldId)
			if sqlite3_step(stmt) != SQLITE_DONE {
				ok = false
			}
			sqlite3_finalize(stmt)
		} else {
			ok = false
		}
	}
	sqlite3_exec(db, ok ? "COMMIT;" : "ROLLBACK;", nil, nil, nil)
}

func getCachedTranscript(recordId: Int64, mediaUUID: String?) -> String? {
	guard let db = getTranscriptDB() else { return nil }
	defer { sqlite3_close(db) }

	let query = "SELECT transcript FROM transcripts WHERE note_id = ? LIMIT 1;"
	var stmt: OpaquePointer?
	if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
		defer { sqlite3_finalize(stmt) }
		sqlite3_bind_int64(stmt, 1, recordId)
		if sqlite3_step(stmt) == SQLITE_ROW {
			if let text = sqlite3_column_text(stmt, 0) {
				return String(cString: text)
			}
		}
	}

	// Migrate legacy note-keyed transcript rows matched by media_uuid
	if let uuid = mediaUUID, !uuid.isEmpty {
		let legacyQuery = "SELECT note_id, transcript FROM transcripts WHERE media_uuid = ? LIMIT 1;"
		var legacyStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, legacyQuery, -1, &legacyStmt, nil) == SQLITE_OK {
			defer { sqlite3_finalize(legacyStmt) }
			sqlite3_bind_text(legacyStmt, 1, (uuid as NSString).utf8String, -1, nil)
			if sqlite3_step(legacyStmt) == SQLITE_ROW {
				let oldId = sqlite3_column_int64(legacyStmt, 0)
				let text = sqlite3_column_text(legacyStmt, 1).map { String(cString: $0) }
				sqlite3_finalize(legacyStmt)
				legacyStmt = nil
				migrateLegacyTranscriptId(db: db, oldId: oldId, newId: recordId)
				return text
			}
		}
	}
	return nil
}

func getCachedSegments(recordId: Int64) -> [TranscriptSegment] {
	guard let db = getTranscriptDB() else { return [] }
	defer { sqlite3_close(db) }

	let query = "SELECT start_time, end_time, speaker, text FROM transcript_segments WHERE note_id = ? ORDER BY start_time ASC;"
	var stmt: OpaquePointer?
	guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
	defer { sqlite3_finalize(stmt) }

	sqlite3_bind_int64(stmt, 1, recordId)
	var segs: [TranscriptSegment] = []
	while sqlite3_step(stmt) == SQLITE_ROW {
		let start = sqlite3_column_double(stmt, 0)
		let end = sqlite3_column_double(stmt, 1)
		let spk = columnText(stmt, 2)
		let txt = columnText(stmt, 3)
		segs.append(TranscriptSegment(startTime: start, endTime: end, speaker: spk, text: txt))
	}
	return segs
}

func saveCachedTranscript(recordId: Int64, noteUUID: String, mediaUUID: String, title: String, dateStr: String, duration: Double, transcript: String, segments: [TranscriptSegment] = [], language: String? = nil) {
	guard let db = getTranscriptDB() else { return }
	defer { sqlite3_close(db) }

	let sql = """
	INSERT OR REPLACE INTO transcripts (note_id, note_uuid, media_uuid, title, date_str, duration, transcript, language, created_at)
	VALUES (?, ?, ?, ?, ?, ?, ?, ?, datetime('now'));
	"""
	var stmt: OpaquePointer?
	guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
	defer { sqlite3_finalize(stmt) }

	sqlite3_bind_int64(stmt, 1, recordId)
	sqlite3_bind_text(stmt, 2, (noteUUID as NSString).utf8String, -1, nil)
	sqlite3_bind_text(stmt, 3, (mediaUUID as NSString).utf8String, -1, nil)
	sqlite3_bind_text(stmt, 4, (title as NSString).utf8String, -1, nil)
	sqlite3_bind_text(stmt, 5, (dateStr as NSString).utf8String, -1, nil)
	sqlite3_bind_double(stmt, 6, duration)
	sqlite3_bind_text(stmt, 7, (transcript as NSString).utf8String, -1, nil)
	if let language, !language.isEmpty {
		sqlite3_bind_text(stmt, 8, (language as NSString).utf8String, -1, nil)
	} else {
		sqlite3_bind_null(stmt, 8)
	}
	sqlite3_step(stmt)

	// Update FTS5
	var delStmt: OpaquePointer?
	if sqlite3_prepare_v2(db, "DELETE FROM transcripts_fts WHERE note_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
		sqlite3_bind_int64(delStmt, 1, recordId)
		sqlite3_step(delStmt)
		sqlite3_finalize(delStmt)
	}

	var ftsStmt: OpaquePointer?
	if sqlite3_prepare_v2(db, "INSERT INTO transcripts_fts (note_id, title, transcript) VALUES (?, ?, ?);", -1, &ftsStmt, nil) == SQLITE_OK {
		sqlite3_bind_int64(ftsStmt, 1, recordId)
		sqlite3_bind_text(ftsStmt, 2, (title as NSString).utf8String, -1, nil)
		sqlite3_bind_text(ftsStmt, 3, (transcript as NSString).utf8String, -1, nil)
		sqlite3_step(ftsStmt)
		sqlite3_finalize(ftsStmt)
	}

	// Update Segments
	if !segments.isEmpty {
		var delSegStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, "DELETE FROM transcript_segments WHERE note_id = ?;", -1, &delSegStmt, nil) == SQLITE_OK {
			sqlite3_bind_int64(delSegStmt, 1, recordId)
			sqlite3_step(delSegStmt)
			sqlite3_finalize(delSegStmt)
		}

		let insSegSQL = "INSERT INTO transcript_segments (note_id, start_time, end_time, speaker, text) VALUES (?, ?, ?, ?, ?);"
		var insSegStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, insSegSQL, -1, &insSegStmt, nil) == SQLITE_OK {
			for s in segments {
				sqlite3_bind_int64(insSegStmt, 1, recordId)
				sqlite3_bind_double(insSegStmt, 2, s.startTime)
				sqlite3_bind_double(insSegStmt, 3, s.endTime)
				sqlite3_bind_text(insSegStmt, 4, (s.speaker as NSString).utf8String, -1, nil)
				sqlite3_bind_text(insSegStmt, 5, (s.text as NSString).utf8String, -1, nil)
				sqlite3_step(insSegStmt)
				sqlite3_reset(insSegStmt)
			}
			sqlite3_finalize(insSegStmt)
		}

		// Update Segments FTS
		var delSegFtsStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, "DELETE FROM transcript_segments_fts WHERE note_id = ?;", -1, &delSegFtsStmt, nil) == SQLITE_OK {
			sqlite3_bind_int64(delSegFtsStmt, 1, recordId)
			sqlite3_step(delSegFtsStmt)
			sqlite3_finalize(delSegFtsStmt)
		}

		let insSegFtsSQL = "INSERT INTO transcript_segments_fts (note_id, start_time, end_time, speaker, text) VALUES (?, ?, ?, ?, ?);"
		var insSegFtsStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, insSegFtsSQL, -1, &insSegFtsStmt, nil) == SQLITE_OK {
			for s in segments {
				sqlite3_bind_int64(insSegFtsStmt, 1, recordId)
				sqlite3_bind_double(insSegFtsStmt, 2, s.startTime)
				sqlite3_bind_double(insSegFtsStmt, 3, s.endTime)
				sqlite3_bind_text(insSegFtsStmt, 4, (s.speaker as NSString).utf8String, -1, nil)
				sqlite3_bind_text(insSegFtsStmt, 5, (s.text as NSString).utf8String, -1, nil)
				sqlite3_step(insSegFtsStmt)
				sqlite3_reset(insSegFtsStmt)
			}
			sqlite3_finalize(insSegFtsStmt)
		}
	}
}

func backupDatabase(sourceDB: OpaquePointer?, destPath: String) -> Bool {
	var destDB: OpaquePointer?
	if sqlite3_open(destPath, &destDB) != SQLITE_OK {
		return false
	}
	defer { sqlite3_close(destDB) }

	guard let backup = sqlite3_backup_init(destDB, "main", sourceDB, "main") else {
		return false
	}
	let stepRes = sqlite3_backup_step(backup, -1)
	sqlite3_backup_finish(backup)
	return stepRes == SQLITE_DONE
}

// MARK: - Audio Discovery & Energy Diarization

func resolveMediaFile(mediaUUID: String?, extensionName: String) -> String? {
	guard let mediaUUID = mediaUUID, !mediaUUID.isEmpty else { return nil }
	let accountsDir = (notesBaseDir as NSString).appendingPathComponent("Accounts")
	guard let accounts = try? FileManager.default.contentsOfDirectory(atPath: accountsDir) else { return nil }

	for acc in accounts {
		let mediaDir = ((accountsDir as NSString).appendingPathComponent(acc) as NSString)
			.appendingPathComponent("Media/\(mediaUUID)")
		if FileManager.default.fileExists(atPath: mediaDir) {
			let enumerator = FileManager.default.enumerator(atPath: mediaDir)
			while let sub = enumerator?.nextObject() as? String {
				if sub.hasSuffix(extensionName) {
					return (mediaDir as NSString).appendingPathComponent(sub)
				}
			}
		}
	}
	return nil
}

func getAudioDuration(filePath: String) -> Double? {
	guard FileManager.default.fileExists(atPath: filePath) else { return nil }
	let url = URL(fileURLWithPath: filePath)
	let asset = AVURLAsset(url: url)
	let duration = CMTimeGetSeconds(asset.duration)
	if duration.isFinite && duration > 0 {
		return duration
	}
	return nil
}

func formatDuration(_ seconds: Double?) -> String {
	guard let sec = seconds, sec > 0 else { return "--:--" }
	return formatTime(sec)
}

func formatFileSize(filePath: String?) -> String {
	guard let path = filePath, let attrs = try? FileManager.default.attributesOfItem(atPath: path),
		  let size = attrs[.size] as? Int64 else {
		return "missing"
	}
	let mb = Double(size) / (1024 * 1024)
	if mb >= 1.0 {
		return String(format: "%.1f MB", mb)
	}
	let kb = Double(size) / 1024
	return String(format: "%.0f KB", kb)
}

func formatDate(_ date: Date) -> String {
	let df = DateFormatter()
	df.dateFormat = "yyyy-MM-dd HH:mm"
	return df.string(from: date)
}

// Check energy on Track 0 (You/mic) vs Track 1 (Remote/telephony)
func detectSpeakerAtTime(movPath: String, time: Double) -> String {
	let url = URL(fileURLWithPath: movPath)
	let asset = AVURLAsset(url: url)
	let tracks = asset.tracks(withMediaType: .audio)
	guard tracks.count >= 2 else { return "" }

	func sampleEnergy(track: AVAssetTrack, at t: Double) -> Float {
		guard let reader = try? AVAssetReader(asset: asset) else { return 0 }
		let startCM = CMTime(seconds: max(0, t - 0.2), preferredTimescale: 44100)
		let durCM = CMTime(seconds: 0.4, preferredTimescale: 44100)
		reader.timeRange = CMTimeRange(start: startCM, duration: durCM)
		let settings: [String: Any] = [
			AVFormatIDKey: kAudioFormatLinearPCM,
			AVLinearPCMBitDepthKey: 16,
			AVLinearPCMIsFloatKey: false,
			AVLinearPCMIsBigEndianKey: false,
			AVNumberOfChannelsKey: 1
		]
		let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
		reader.add(output)
		reader.startReading()
		var sum: Float = 0
		var count = 0
		while let s = output.copyNextSampleBuffer() {
			if let b = CMSampleBufferGetDataBuffer(s) {
				let len = CMBlockBufferGetDataLength(b)
				var data = [Int16](repeating: 0, count: len / 2)
				CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: len, destination: &data)
				for v in data { sum += abs(Float(v)); count += 1 }
			}
		}
		return count > 0 ? sum / Float(count) : 0
	}

	let e0 = sampleEnergy(track: tracks[0], at: time) // You
	let e1 = sampleEnergy(track: tracks[1], at: time) // Remote
	if e0 > e1 * 1.4 { return "You" }
	if e1 > e0 * 1.4 { return "Remote" }
	return ""
}

// MARK: - Query Notes

func fetchCallRecords() -> [CallRecord] {
	let records = fetchCallRecords(
		notesDBPath: notesDBPath,
		sourceDir: resolveDefaultSourceDir(),
		sourceMode: resolveSourceMode(),
		transcriptFor: getCachedTranscript)
	if records.isEmpty
		&& !FileManager.default.fileExists(atPath: notesDBPath)
		&& resolveDefaultSourceDir() == nil {
		fputs("Notice: Apple Notes database not found at \(notesDBPath) and no source folder configured.\n", stderr)
		fputs("Set a synced folder with: callvault config source-dir <dir>\n", stderr)
	}
	return records
}

public func fetchCallRecords(
	notesDBPath: String,
	sourceDir: String?,
	sourceMode: SourceMode = .auto,
	transcriptFor: @escaping (Int64, String?) -> String?
) -> [CallRecord] {
	fetchCallRecords(
		notesDBPath: notesDBPath,
		sourceDir: sourceDir,
		sourceMode: sourceMode,
		transcriptFor: transcriptFor,
		notesFetcher: { fetchNotesRecords(notesDBPath: notesDBPath, transcriptFor: transcriptFor) },
		folderFetcher: { fetchFolderRecords(dir: $0) { transcriptFor($0, nil) } }
	)
}

public func fetchCallRecords(
	notesDBPath: String,
	sourceDir: String?,
	sourceMode: SourceMode,
	transcriptFor: @escaping (Int64, String?) -> String?,
	notesFetcher: @escaping () -> [CallRecord],
	folderFetcher: @escaping (String) -> [CallRecord]
) -> [CallRecord] {
	switch sourceMode {
	case .notes:
		return notesFetcher()
	case .folder:
		guard let src = sourceDir else { return [] }
		return folderFetcher(src)
	case .auto:
		if FileManager.default.fileExists(atPath: notesDBPath) {
			return notesFetcher()
		}
		guard let src = sourceDir else { return [] }
		return folderFetcher(src)
	}
}

func fetchNotesRecords(notesDBPath: String, transcriptFor: (Int64, String?) -> String?) -> [CallRecord] {
	guard let db = getNotesDB(path: notesDBPath) else { return [] }
	defer { sqlite3_close(db) }

	let query = """
	SELECT
		COALESCE(a.Z_PK, n.Z_PK),
		n.Z_PK,
		COALESCE(n.ZIDENTIFIER, ''),
		COALESCE(n.ZTITLE1, 'Call Recording'),
		COALESCE(a.ZCREATIONDATE, n.ZCREATIONDATE3, n.ZCREATIONDATE, 0.0),
		COALESCE(n.ZMODIFICATIONDATE1, 0.0),
		m.ZIDENTIFIER,
		(
			SELECT mm.ZIDENTIFIER
			FROM ZICCLOUDSYNCINGOBJECT am
			JOIN ZICCLOUDSYNCINGOBJECT mm ON mm.Z_PK = am.ZMEDIA
			WHERE am.ZNOTE = n.Z_PK
			  AND (am.ZMARKEDFORDELETION IS NULL OR am.ZMARKEDFORDELETION = 0)
			  AND mm.ZFILENAME LIKE '%.MOV'
			  AND (
				  am.ZPARENTATTACHMENT = a.Z_PK
				  OR (
					  am.ZPARENTATTACHMENT IS NULL
					  AND (
						  SELECT COUNT(*)
						  FROM ZICCLOUDSYNCINGOBJECT a2
						  JOIN ZICCLOUDSYNCINGOBJECT m2 ON m2.Z_PK = a2.ZMEDIA
						  WHERE a2.ZNOTE = n.Z_PK
						    AND (a2.ZMARKEDFORDELETION IS NULL OR a2.ZMARKEDFORDELETION = 0)
						    AND (m2.ZFILENAME LIKE '%.m4a' OR m2.ZFILENAME LIKE '%Recording%')
					  ) = 1
				  )
			  )
			LIMIT 1
		)
	FROM ZICCLOUDSYNCINGOBJECT n
	LEFT JOIN ZICCLOUDSYNCINGOBJECT a
		ON a.ZNOTE = n.Z_PK
	   AND (a.ZMARKEDFORDELETION IS NULL OR a.ZMARKEDFORDELETION = 0)
	   AND a.ZMEDIA IN (
		   SELECT Z_PK FROM ZICCLOUDSYNCINGOBJECT
		   WHERE ZFILENAME LIKE '%.m4a' OR ZFILENAME LIKE '%Recording%'
	   )
	LEFT JOIN ZICCLOUDSYNCINGOBJECT m ON m.Z_PK = a.ZMEDIA
	WHERE (n.ZHOSTAPPLICATIONIDENTIFIER = 'com.apple.mobilephone' OR n.ZTITLE1 LIKE 'Call Recording%')
	  AND (n.ZMARKEDFORDELETION IS NULL OR n.ZMARKEDFORDELETION = 0)
	ORDER BY COALESCE(a.ZCREATIONDATE, n.ZCREATIONDATE3, n.ZCREATIONDATE, 0.0) DESC;
	"""

	var stmt: OpaquePointer?
	guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else {
		let errMsg = String(cString: sqlite3_errmsg(db))
		fputs("Error executing query: \(errMsg)\n", stderr)
		return []
	}
	defer { sqlite3_finalize(stmt) }

	var records: [CallRecord] = []
	var seenIds = Set<Int64>()

	while sqlite3_step(stmt) == SQLITE_ROW {
		let recordId = sqlite3_column_int64(stmt, 0)
		let notePk = sqlite3_column_int64(stmt, 1)
		if seenIds.contains(recordId) { continue }
		seenIds.insert(recordId)

		let uuid = columnText(stmt, 2)
		var title = columnText(stmt, 3)
		if title.isEmpty {
			title = "Call Recording"
		}
		let rawCreated = sqlite3_column_double(stmt, 4)
		let rawModified = sqlite3_column_double(stmt, 5)

		let createdDate = Date(timeIntervalSinceReferenceDate: rawCreated)
		let modifiedDate = Date(timeIntervalSinceReferenceDate: rawModified)

		let mediaUUID = columnTextOpt(stmt, 6)
		let movUUID = columnTextOpt(stmt, 7)

		let audioPath = resolveMediaFile(mediaUUID: mediaUUID, extensionName: ".m4a")
		let movPath = resolveMediaFile(mediaUUID: movUUID, extensionName: ".MOV")
		let duration = audioPath != nil ? getAudioDuration(filePath: audioPath!) : nil
		let transcript = transcriptFor(recordId, mediaUUID)

		records.append(CallRecord(
			id: recordId,
			noteId: notePk,
			noteUUID: uuid,
			title: title,
			createdAt: createdDate,
			modifiedAt: modifiedDate,
			mediaUUID: mediaUUID,
			movUUID: movUUID,
			localAudioPath: audioPath,
			localMovPath: movPath,
			durationSeconds: duration,
			transcript: transcript
		))
	}

	return records
}

// MARK: - Synced Folder Source

// Folder files become records keyed by a content fingerprint so re-scans are
// idempotent: renames never re-import and identical copies collapse to one record.
let folderAudioExtensions: Set<String> = ["m4a", "wav", "mp3"]

public func isFolderAudioFile(_ name: String) -> Bool {
	folderAudioExtensions.contains((name as NSString).pathExtension.lowercased())
}

public func isFolderMovFile(_ name: String) -> Bool {
	(name as NSString).pathExtension.lowercased() == "mov"
}

public func folderTitle(forPath: String) -> String {
	((forPath as NSString).lastPathComponent as NSString).deletingPathExtension
}

func folderIDFromDigest(_ digest: SHA256.Digest) -> Int64 {
	var value: UInt32 = 0
	for byte in digest.prefix(4) {
		value = (value << 8) | UInt32(byte)
	}
	let id = Int64(value & 0x7FFF_FFFF)
	return id == 0 ? 1 : id
}

public func folderRecordID(contents: Data) -> Int64 {
	var hasher = SHA256()
	hasher.update(data: contents)
	return folderIDFromDigest(hasher.finalize())
}

public func folderRecordID(filePath: String) -> Int64? {
	guard let handle = FileHandle(forReadingAtPath: filePath) else { return nil }
	defer { try? handle.close() }
	var hasher = SHA256()
	do {
		while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
			hasher.update(data: chunk)
		}
	} catch {
		return nil
	}
	return folderIDFromDigest(hasher.finalize())
}

public func pairMovPath(forAudioPath: String) -> String? {
	let dir = (forAudioPath as NSString).deletingLastPathComponent
	let base = ((forAudioPath as NSString).lastPathComponent as NSString).deletingPathExtension
	// Match case-insensitively but return the on-disk spelling so the path is
	// exact regardless of filesystem case sensitivity (APFS is case-insensitive
	// by default).
	let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
	for name in names where (name as NSString).pathExtension.lowercased() == "mov"
		&& ((name as NSString).deletingPathExtension).lowercased() == base.lowercased() {
		return (dir as NSString).appendingPathComponent(name)
	}
	return nil
}

func makeFolderRecord(audioPath: String, movPath: String?, id: Int64, transcriptFor: (Int64) -> String?) -> CallRecord {
	let attrs = try? FileManager.default.attributesOfItem(atPath: audioPath)
	let date = (attrs?[.modificationDate] as? Date) ?? (attrs?[.creationDate] as? Date) ?? Date()
	return CallRecord(
		id: id,
		noteId: id,
		noteUUID: audioPath,
		title: folderTitle(forPath: audioPath),
		createdAt: date,
		modifiedAt: date,
		mediaUUID: nil,
		movUUID: nil,
		localAudioPath: audioPath,
		localMovPath: movPath,
		durationSeconds: getAudioDuration(filePath: audioPath),
		transcript: transcriptFor(id)
	)
}

public func fetchFolderRecords(dir: String, transcriptFor: (Int64) -> String?) -> [CallRecord] {
	guard let enumerator = FileManager.default.enumerator(atPath: dir) else { return [] }

	var audioPaths: [String] = []
	var movPaths: [String] = []
	while let rel = enumerator.nextObject() as? String {
		let components = rel.split(separator: "/").map(String.init)
		if components.contains(where: { $0.hasPrefix(".") }) { continue }
		let name = (rel as NSString).lastPathComponent
		let full = (dir as NSString).appendingPathComponent(rel)
		var isDir: ObjCBool = false
		guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
		if isFolderAudioFile(name) {
			audioPaths.append(full)
		} else if isFolderMovFile(name) {
			movPaths.append(full)
		}
	}

	var records: [CallRecord] = []
	var seen = Set<Int64>()
	var consumedMovs = Set<String>()

	for audio in audioPaths {
		guard let id = folderRecordID(filePath: audio) else { continue }
		if seen.contains(id) { continue }
		seen.insert(id)
		let mov = pairMovPath(forAudioPath: audio)
		if let mov { consumedMovs.insert(mov) }
		records.append(makeFolderRecord(audioPath: audio, movPath: mov, id: id, transcriptFor: transcriptFor))
	}

	// Lone .MOV files are the raw dual-track capture: make them their own
	// records and their own diarization source.
	for mov in movPaths.sorted() where !consumedMovs.contains(mov) {
		guard let id = folderRecordID(filePath: mov) else { continue }
		if seen.contains(id) { continue }
		seen.insert(id)
		records.append(makeFolderRecord(audioPath: mov, movPath: mov, id: id, transcriptFor: transcriptFor))
	}

	return records.sorted { $0.createdAt > $1.createdAt }
}

func findCallRecord(target: String, in records: [CallRecord]) -> CallRecord? {
	if let exact = records.first(where: { String($0.id) == target }) {
		return exact
	}
	let byNoteId = records.filter { String($0.noteId) == target }
	if byNoteId.count == 1 {
		return byNoteId[0]
	} else if byNoteId.count > 1 {
		let ids = byNoteId.map { String($0.id) }.joined(separator: ", ")
		fputs("Error: Note '\(target)' contains multiple call recordings (\(ids)). Specify one of those recording IDs.\n", stderr)
		exit(1)
	}
	if let byMedia = records.first(where: { $0.mediaUUID == target }) {
		return byMedia
	}
	let byNoteUUID = records.filter { $0.noteUUID == target }
	if byNoteUUID.count == 1 {
		return byNoteUUID[0]
	} else if byNoteUUID.count > 1 {
		let ids = byNoteUUID.map { String($0.id) }.joined(separator: ", ")
		fputs("Error: Note UUID '\(target)' contains multiple call recordings (\(ids)). Specify one of those recording IDs.\n", stderr)
		exit(1)
	}
	return records.first(where: { $0.title.lowercased().contains(target.lowercased()) })
}

// MARK: - Speech Recognition & Segment Generation

// MARK: mlx-whisper engine

final class StderrBuffer {
	var data = Data()
}

public func whisperLanguageCode(from raw: String?) -> String? {
	guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
		return nil
	}
	let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
	let base = trimmed.split(separator: "-").first.map(String.init) ?? trimmed
	let aliases: [String: String] = [
		"russian": "ru", "english": "en", "spanish": "es", "french": "fr",
		"german": "de", "italian": "it", "portuguese": "pt", "japanese": "ja",
		"korean": "ko", "chinese": "zh", "arabic": "ar", "armenian": "hy",
		"ukrainian": "uk"
	]
	if let mapped = aliases[base] { return mapped }
	if let mapped = aliases[trimmed] { return mapped }
	return base
}

public func parseMLXWhisperJSON(_ data: Data) -> (language: String?, text: String, segments: [TranscriptSegment])? {
	guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		  let text = obj["text"] as? String,
		  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
		  let segsRaw = obj["segments"] as? [[String: Any]] else {
		return nil
	}
	let language = obj["language"] as? String
	var segments: [TranscriptSegment] = []
	for s in segsRaw {
		guard let start = s["start"] as? Double,
			  let end = s["end"] as? Double,
			  let text = s["text"] as? String else { continue }
		segments.append(TranscriptSegment(startTime: start, endTime: end, speaker: "", text: text))
	}
	return (language, text, segments)
}

func resolveMLXWhisperBin() -> String? {
	if let fromEnv = ProcessInfo.processInfo.environment["CALLVAULT_MLX_WHISPER_BIN"], !fromEnv.isEmpty {
		return (fromEnv as NSString).expandingTildeInPath
	}
	let candidates = [
		"/usr/local/bin/mlx_whisper",
		"/opt/homebrew/bin/mlx_whisper",
		("~/.local/bin/mlx_whisper" as NSString).expandingTildeInPath
	]
	for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
		return c
	}
	for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":") {
		let c = (dir as NSString).appendingPathComponent("mlx_whisper")
		if !dir.isEmpty && FileManager.default.isExecutableFile(atPath: c) {
			return c
		}
	}
	return nil
}

func resolveWhisperModel() -> String {
	ProcessInfo.processInfo.environment["CALLVAULT_WHISPER_MODEL"] ?? "mlx-community/whisper-large-v3-turbo"
}

func transcribeWithMLXWhisper(filePath: String, movPath: String?, duration: Double?, lang: String?) -> (transcript: String, segments: [TranscriptSegment], language: String?)? {
	guard let bin = resolveMLXWhisperBin() else {
		fputs("Error: mlx_whisper binary not found. Install it (e.g. `uv tool install mlx-whisper`) or set CALLVAULT_MLX_WHISPER_BIN.\n", stderr)
		return nil
	}

	let tempDir = FileManager.default.temporaryDirectory
		.appendingPathComponent("callvault-mlx-\(UUID().uuidString)").path
	try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
	defer { try? FileManager.default.removeItem(atPath: tempDir) }

	var args = [
		filePath,
		"--model", resolveWhisperModel(),
		"--output-dir", tempDir,
		// Explicit output name: basename-derived names collide on emoji/suffix
		// variants (observed: two inputs produced one output file).
		"--output-name", "transcript",
		"--output-format", "json",
		"--verbose", "False"
	]
	if let lang, !lang.isEmpty {
		args += ["--language", lang]
	}

	let proc = Process()
	proc.executableURL = URL(fileURLWithPath: bin)
	proc.arguments = args
	proc.standardInput = FileHandle.nullDevice
	let errPipe = Pipe()
	proc.standardError = errPipe
	do {
		try proc.run()
	} catch {
		fputs("Error launching mlx_whisper: \(error.localizedDescription)\n", stderr)
		return nil
	}

	// Drain stderr while the process runs so verbose model-download output
	// cannot fill the pipe buffer and deadlock waitUntilExit().
	let errBuffer = StderrBuffer()
	let errDone = DispatchSemaphore(value: 0)
	DispatchQueue.global(qos: .userInitiated).async {
		errBuffer.data = errPipe.fileHandleForReading.readDataToEndOfFile()
		errDone.signal()
	}
	proc.waitUntilExit()
	errDone.wait()

	let errText = String(data: errBuffer.data, encoding: .utf8) ?? ""
	guard proc.terminationStatus == 0 else {
		fputs("mlx_whisper failed: \(errText)\n", stderr)
		return nil
	}

	let jsonPath = (tempDir as NSString).appendingPathComponent("transcript.json")
	guard let data = try? Data(contentsOf: URL(fileURLWithPath: jsonPath)),
		  let parsed = parseMLXWhisperJSON(data) else {
		fputs("Error: mlx_whisper produced no usable transcript output.\n", stderr)
		return nil
	}

	// Diarize: assign speakers from the dual-track .MOV at segment midpoints,
	// same rule as the Apple path. Mono recordings keep empty speaker labels.
	var segments = parsed.segments
	if let mp = movPath, FileManager.default.fileExists(atPath: mp) {
		segments = segments.map { s in
			let spk = detectSpeakerAtTime(movPath: mp, time: (s.startTime + s.endTime) / 2.0)
			return TranscriptSegment(startTime: s.startTime, endTime: s.endTime, speaker: spk, text: s.text)
		}
	}

	return (parsed.text, segments, parsed.language ?? lang)
}

// Dispatch transcription to the configured engine; defaults to Apple Speech
// so the existing Notes flow is unchanged. Unknown engine names fail loudly
// rather than silently falling back to Apple's servers.
func transcribeWithEngine(engine: String, filePath: String, movPath: String?, duration: Double?, lang: String?) -> (transcript: String, segments: [TranscriptSegment], language: String?)? {
	guard let normalized = normalizeEngineName(engine) else {
		fputs("Error: unknown transcription engine '\(engine)'. Expected 'apple' or 'mlx-whisper'.\n", stderr)
		return nil
	}
	if normalized == "mlx-whisper" {
		return transcribeWithMLXWhisper(filePath: filePath, movPath: movPath, duration: duration, lang: whisperLanguageCode(from: lang))
	}
	guard let res = transcribeAudio(filePath: filePath, movPath: movPath, duration: duration, lang: lang) else { return nil }
	return (res.transcript, res.segments, lang)
}

func resolveSpeechRecognizer(localeIdentifier: String?) -> SFSpeechRecognizer? {
	let raw = localeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
	if raw.isEmpty {
		if let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), rec.isAvailable {
			return rec
		}
		return SFSpeechRecognizer()
	}
	let lower = raw.lowercased()
	var candidates: [String] = []
	switch lower {
	case "es", "spanish", "es-419":
		candidates = ["es-419", "es-ES", "es-US", "es-MX", "es"]
	case "en", "english", "en-us":
		candidates = ["en-US", "en-GB", "en-CA", "en-AU", "en"]
	case "fr", "french":
		candidates = ["fr-FR", "fr-CA", "fr"]
	case "de", "german":
		candidates = ["de-DE", "de-AT", "de-CH", "de"]
	case "it", "italian":
		candidates = ["it-IT", "it"]
	case "pt", "portuguese":
		candidates = ["pt-BR", "pt-PT", "pt"]
	case "ru", "russian":
		candidates = ["ru-RU", "ru"]
	case "zh", "chinese":
		candidates = ["zh-CN", "zh-TW", "zh-HK"]
	case "ja", "japanese":
		candidates = ["ja-JP", "ja"]
	case "ko", "korean":
		candidates = ["ko-KR", "ko"]
	case "ar", "arabic":
		candidates = ["ar-SA", "ar"]
	default:
		candidates = [raw, raw.replacingOccurrences(of: "_", with: "-")]
	}
	for id in candidates {
		if let rec = SFSpeechRecognizer(locale: Locale(identifier: id)), rec.isAvailable {
			return rec
		}
	}
	if let rec = SFSpeechRecognizer(locale: Locale(identifier: raw)), rec.isAvailable {
		return rec
	}
	fputs("Warning: Speech recognizer not available for '\(raw)'. Falling back to default.\n", stderr)
	return SFSpeechRecognizer()
}

func transcribeAudio(filePath: String, movPath: String?, duration: Double?, lang: String?) -> (transcript: String, segments: [TranscriptSegment])? {
	guard FileManager.default.fileExists(atPath: filePath) else { return nil }
	let fileURL = URL(fileURLWithPath: filePath)
	guard let recognizer = resolveSpeechRecognizer(localeIdentifier: lang), recognizer.isAvailable else {
		fputs("Error: Speech recognizer is not available on this system.\n", stderr)
		return nil
	}

	let request = SFSpeechURLRecognitionRequest(url: fileURL)
	if recognizer.supportsOnDeviceRecognition {
		request.requiresOnDeviceRecognition = true
	}

	var rawWords: [(word: String, start: Double, end: Double)] = []
	var maxTimestamp: TimeInterval = -1.0
	var isDone = false

	let task = recognizer.recognitionTask(with: request) { result, error in
		if let result = result {
			for seg in result.bestTranscription.segments {
				if seg.timestamp > maxTimestamp {
					maxTimestamp = seg.timestamp
					rawWords.append((word: seg.substring, start: seg.timestamp, end: seg.timestamp + seg.duration))
				}
			}
			if result.isFinal {
				isDone = true
			}
		}
		if error != nil {
			isDone = true
		}
	}

	let dur = duration ?? 60.0
	let timeout = max(30.0, dur * 2.0 + 10.0)
	let deadline = Date().addingTimeInterval(timeout)
	var lastReport = Date()

	while !isDone && Date() < deadline {
		RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
		if Date().timeIntervalSince(lastReport) >= 5.0 {
			lastReport = Date()
			fputs("[\(rawWords.count) words]... ", stderr)
		}
	}

	if !isDone {
		task.cancel()
	}

	guard !rawWords.isEmpty else { return nil }

	// Group raw words into natural dialogue sentences and assign speakers
	var segments: [TranscriptSegment] = []
	var currentSentence: [String] = []
	var segStart: Double = rawWords[0].start
	var segEnd: Double = rawWords[0].end

	for (i, w) in rawWords.enumerated() {
		currentSentence.append(w.word)
		segEnd = w.end

		let isLast = (i == rawWords.count - 1)
		let nextGap = !isLast ? (rawWords[i + 1].start - w.end) : 0
		let endsWithPunct = w.word.hasSuffix(".") || w.word.hasSuffix("?") || w.word.hasSuffix("!")

		if isLast || nextGap > 1.2 || (endsWithPunct && currentSentence.count >= 4) {
			let text = currentSentence.joined(separator: " ")
			var spk = ""
			if let mp = movPath, FileManager.default.fileExists(atPath: mp) {
				spk = detectSpeakerAtTime(movPath: mp, time: (segStart + segEnd) / 2.0)
			}
			segments.append(TranscriptSegment(startTime: segStart, endTime: segEnd, speaker: spk, text: text))

			currentSentence = []
			if !isLast {
				segStart = rawWords[i + 1].start
			}
		}
	}

	let fullText = rawWords.map { $0.word }.joined(separator: " ")
	return (transcript: fullText, segments: segments)
}

// MARK: - Actions

func pad(_ s: String, _ len: Int) -> String {
	if s.count >= len { return String(s.prefix(len)) }
	return s.padding(toLength: len, withPad: " ", startingAt: 0)
}

func listCalls(limit: Int?, includeAll: Bool, dateFilter: DateFilter, jsonOutput: Bool) {
	let records = fetchCallRecords()

	let filtered: [CallRecord]
	let calendar = Calendar.current
	switch dateFilter {
	case .today:
		filtered = records.filter { calendar.isDateInToday($0.createdAt) }
	case .yesterday:
		filtered = records.filter { calendar.isDateInYesterday($0.createdAt) }
	case .sinceDays(let days):
		if let cutoff = calendar.date(byAdding: .day, value: -days, to: Date()) {
			filtered = records.filter { $0.createdAt >= cutoff }
		} else {
			filtered = records
		}
	case .none:
		filtered = records
	}

	let count = includeAll ? filtered.count : (limit ?? 10)
	let slice = Array(filtered.prefix(count))

	if jsonOutput {
		var arr: [[String: Any]] = []
		for r in slice {
			var d: [String: Any] = [
				"id": r.id,
				"note_id": r.noteId,
				"uuid": r.noteUUID,
				"media_uuid": r.mediaUUID ?? "",
				"title": r.title,
				"created": formatDate(r.createdAt),
				"duration_seconds": r.durationSeconds ?? 0,
				"duration_formatted": formatDuration(r.durationSeconds),
				"has_audio": r.localAudioPath != nil,
				"audio_size": formatFileSize(filePath: r.localAudioPath),
				"is_transcribed": r.transcript != nil
			]
			if let t = r.transcript { d["transcript"] = t }
			if let p = r.localAudioPath { d["audio_path"] = p }
			if let m = r.localMovPath { d["mov_path"] = m }
			arr.append(d)
		}
		if let data = try? JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted]),
		   let jsonStr = String(data: data, encoding: .utf8) {
			print(jsonStr)
		}
		return
	}

	if slice.isEmpty {
		print("No call recordings found.")
		return
	}

	let idWidth = max(5, slice.map { String($0.id).count }.max() ?? 5)
	print("\(pad("ID", idWidth)) | \(pad("DATE", 16)) | \(pad("DUR", 7)) | \(pad("AUDIO", 8)) | \(pad("TITLE", 32)) | TRANSCRIPT PREVIEW")
	print(String(repeating: "-", count: 100))

	for r in slice {
		let preview: String
		if let t = r.transcript, !t.isEmpty {
			preview = t.replacingOccurrences(of: "\n", with: " ")
		} else {
			preview = "(not transcribed)"
		}
		let trimmedPreview = preview.count > 35 ? String(preview.prefix(32)) + "..." : preview
		let trimmedTitle = r.title.count > 30 ? String(r.title.prefix(27)) + "..." : r.title

		print("\(pad(String(r.id), idWidth)) | \(pad(formatDate(r.createdAt), 16)) | \(pad(formatDuration(r.durationSeconds), 7)) | \(pad(formatFileSize(filePath: r.localAudioPath), 8)) | \(pad(trimmedTitle, 32)) | \(trimmedPreview)")
	}
}

func readCall(target: String, autoTranscribe: Bool, jsonOutput: Bool) {
	let records = fetchCallRecords()
	guard var r = findCallRecord(target: target, in: records) else {
		fputs("Error: Call recording '\(target)' not found.\n", stderr)
		exit(1)
	}

	if (r.transcript == nil || r.transcript!.isEmpty) && autoTranscribe {
		if let audioPath = r.localAudioPath {
			print("[\(r.id)] Transcribing audio on-the-fly...", terminator: " ")
			fflush(stdout)
			if let res = transcribeWithEngine(engine: resolveDefaultEngine(), filePath: audioPath, movPath: r.localMovPath, duration: r.durationSeconds, lang: resolveDefaultLanguage()) {
				saveCachedTranscript(
					recordId: r.id,
					noteUUID: r.noteUUID,
					mediaUUID: r.mediaUUID ?? "",
					title: r.title,
					dateStr: formatDate(r.createdAt),
					duration: r.durationSeconds ?? 0,
					transcript: res.transcript,
					segments: res.segments,
					language: res.language
				)
				r.transcript = res.transcript
				print("done.\n")
			} else {
				print("failed.\n")
			}
		}
	}

	let segments = getCachedSegments(recordId: r.id)

	if jsonOutput {
		var segArray: [[String: Any]] = []
		for s in segments {
			segArray.append([
				"start": s.startTime,
				"end": s.endTime,
				"start_formatted": formatTime(s.startTime),
				"speaker": s.speaker,
				"text": s.text
			])
		}
		let d: [String: Any] = [
			"id": r.id,
			"note_id": r.noteId,
			"uuid": r.noteUUID,
			"media_uuid": r.mediaUUID ?? "",
			"title": r.title,
			"created": formatDate(r.createdAt),
			"modified": formatDate(r.modifiedAt),
			"duration_seconds": r.durationSeconds ?? 0,
			"duration_formatted": formatDuration(r.durationSeconds),
			"has_audio": r.localAudioPath != nil,
			"audio_path": r.localAudioPath ?? "",
			"mov_path": r.localMovPath ?? "",
			"audio_size": formatFileSize(filePath: r.localAudioPath),
			"is_transcribed": r.transcript != nil,
			"transcript": r.transcript ?? "",
			"segments": segArray
		]
		if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]),
		   let jsonStr = String(data: data, encoding: .utf8) {
			print(jsonStr)
		}
		return
	}

	print("# Call Recording [\(r.id)]")
	print("Title:      \(r.title)")
	print("Note ID:    \(r.noteId)")
	print("UUID:       \(r.noteUUID)")
	print("Date:       \(formatDate(r.createdAt))")
	print("Duration:   \(formatDuration(r.durationSeconds))")
	print("Audio File: \(r.localAudioPath ?? "Not found on disk")")
	print("Audio Size: \(formatFileSize(filePath: r.localAudioPath))")
	print("")

	print("## Transcript")
	if !segments.isEmpty {
		for s in segments {
			let spkLabel = s.speaker.isEmpty ? "" : "(\(s.speaker)) "
			print("[\(formatTime(s.startTime))] \(spkLabel)\(s.text)")
		}
	} else if let t = r.transcript, !t.isEmpty {
		print(t)
	} else {
		print("(Not transcribed yet. Run `callvault read \(r.id) -t` or `transcribe \(r.id)`)")
	}
}

func transcribeCall(target: String, lang: String?, engine: String, force: Bool) {
	guard let engine = normalizeEngineName(engine) else {
		fputs("Error: unknown transcription engine '\(engine)'. Expected 'apple' or 'mlx-whisper'.\n", stderr)
		exit(1)
	}
	let records = fetchCallRecords()

	let toProcess: [CallRecord]
	if target == "--all" {
		toProcess = records
	} else {
		guard let match = findCallRecord(target: target, in: records) else {
			fputs("Error: Call recording '\(target)' not found.\n", stderr)
			exit(1)
		}
		toProcess = [match]
	}

	for r in toProcess {
		if !force, let cached = r.transcript, !cached.isEmpty {
			print("[\(r.id)] \"\(r.title)\" (Already cached):")
			let segs = getCachedSegments(recordId: r.id)
			if !segs.isEmpty {
				for s in segs {
					let spk = s.speaker.isEmpty ? "" : "(\(s.speaker)) "
					print("[\(formatTime(s.startTime))] \(spk)\(s.text)")
				}
			} else {
				print(cached)
			}
			print("")
			continue
		}

		guard let audioPath = r.localAudioPath else {
			print("[\(r.id)] \"\(r.title)\": No local audio file found on disk.")
			continue
		}

		print("[\(r.id)] \"\(r.title)\" (\(formatDuration(r.durationSeconds))) transcribing...", terminator: " ")
		fflush(stdout)

		if let res = transcribeWithEngine(engine: engine, filePath: audioPath, movPath: r.localMovPath, duration: r.durationSeconds, lang: lang), !res.transcript.isEmpty {
			saveCachedTranscript(
				recordId: r.id,
				noteUUID: r.noteUUID,
				mediaUUID: r.mediaUUID ?? "",
				title: r.title,
				dateStr: formatDate(r.createdAt),
				duration: r.durationSeconds ?? 0,
				transcript: res.transcript,
				segments: res.segments,
				language: res.language
			)
			print("done.")
			print("--------------------------------------------------------------------------------")
			for s in res.segments {
				let spk = s.speaker.isEmpty ? "" : "(\(s.speaker)) "
				print("[\(formatTime(s.startTime))] \(spk)\(s.text)")
			}
			print("--------------------------------------------------------------------------------\n")
		} else {
			print("failed or returned empty transcript.")
		}
	}
}

func searchCalls(query: String, autoTranscribe: Bool) {
	let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
	guard !cleanQuery.isEmpty else {
		fputs("Error: Search query cannot be empty.\n", stderr)
		exit(1)
	}

	var records = fetchCallRecords()

	if autoTranscribe {
		for i in 0..<records.count {
			if records[i].transcript == nil || records[i].transcript!.isEmpty {
				if let p = records[i].localAudioPath {
					print("[\(records[i].id)] Transcribing \"\(records[i].title)\" for search...", terminator: " ")
					fflush(stdout)
					if let res = transcribeWithEngine(engine: resolveDefaultEngine(), filePath: p, movPath: records[i].localMovPath, duration: records[i].durationSeconds, lang: resolveDefaultLanguage()) {
						saveCachedTranscript(
							recordId: records[i].id,
							noteUUID: records[i].noteUUID,
							mediaUUID: records[i].mediaUUID ?? "",
							title: records[i].title,
							dateStr: formatDate(records[i].createdAt),
							duration: records[i].durationSeconds ?? 0,
							transcript: res.transcript,
							segments: res.segments,
							language: res.language
						)
						records[i].transcript = res.transcript
						print("done.")
					} else {
						print("failed.")
					}
				}
			}
		}
	}

	guard let db = getTranscriptDB() else {
		fputs("Error: Could not open transcripts database.\n", stderr)
		return
	}
	defer { sqlite3_close(db) }

	// First query FTS5 with Porter Stemming
	var matchingNoteIds: [Int64] = []
	let sanitizedFts = sanitizeFtsQuery(cleanQuery)

	// 1. Query segments FTS first
	var segMatchesByNote: [Int64: [String]] = [:]
	let segFtsQuery = "SELECT note_id, start_time, speaker, text FROM transcript_segments_fts WHERE transcript_segments_fts MATCH ? ORDER BY note_id, start_time ASC;"
	var segFtsStmt: OpaquePointer?
	if sqlite3_prepare_v2(db, segFtsQuery, -1, &segFtsStmt, nil) == SQLITE_OK {
		sqlite3_bind_text(segFtsStmt, 1, (sanitizedFts as NSString).utf8String, -1, nil)
		while sqlite3_step(segFtsStmt) == SQLITE_ROW {
			let nid = sqlite3_column_int64(segFtsStmt, 0)
			let st = sqlite3_column_double(segFtsStmt, 1)
			let spk = columnText(segFtsStmt, 2)
			let txt = columnText(segFtsStmt, 3)
			let spkLabel = spk.isEmpty ? "" : "(\(spk)) "
			if segMatchesByNote[nid] == nil { segMatchesByNote[nid] = [] }
			segMatchesByNote[nid]?.append("At [\(formatTime(st))] \(spkLabel)\"\(txt)\"")
			if !matchingNoteIds.contains(nid) {
				matchingNoteIds.append(nid)
			}
		}
		sqlite3_finalize(segFtsStmt)
	}

	// 2. Also query full transcripts FTS for older recordings without segments
	let ftsQuery = "SELECT DISTINCT note_id FROM transcripts_fts WHERE transcripts_fts MATCH ?;"
	var stmt: OpaquePointer?
	if sqlite3_prepare_v2(db, ftsQuery, -1, &stmt, nil) == SQLITE_OK {
		sqlite3_bind_text(stmt, 1, (sanitizedFts as NSString).utf8String, -1, nil)
		while sqlite3_step(stmt) == SQLITE_ROW {
			let nid = sqlite3_column_int64(stmt, 0)
			if !matchingNoteIds.contains(nid) {
				matchingNoteIds.append(nid)
			}
		}
		sqlite3_finalize(stmt)
	}

	// Fallback to title and LIKE if FTS produced 0 results
	if matchingNoteIds.isEmpty {
		let likeQuery = "SELECT DISTINCT note_id FROM transcripts WHERE title LIKE ? OR transcript LIKE ?;"
		if sqlite3_prepare_v2(db, likeQuery, -1, &stmt, nil) == SQLITE_OK {
			let likeParam = "%\(cleanQuery)%"
			sqlite3_bind_text(stmt, 1, (likeParam as NSString).utf8String, -1, nil)
			sqlite3_bind_text(stmt, 2, (likeParam as NSString).utf8String, -1, nil)
			while sqlite3_step(stmt) == SQLITE_ROW {
				matchingNoteIds.append(sqlite3_column_int64(stmt, 0))
			}
			sqlite3_finalize(stmt)
		}
	}

	// Also check note titles in Notes DB directly
	for r in records {
		if r.title.lowercased().contains(cleanQuery.lowercased()) && !matchingNoteIds.contains(r.id) {
			matchingNoteIds.append(r.id)
		}
	}

	let untranscribedCount = records.filter { $0.transcript == nil || $0.transcript!.isEmpty }.count

	if matchingNoteIds.isEmpty {
		print("No call recordings found matching '\(query)'.")
		if untranscribedCount > 0 {
			print("Notice: \(untranscribedCount) recording(s) have not been transcribed yet. Run `callvault search \"\(query)\" -t` or `callvault sync`.")
		}
		return
	}

	let matchedRecords = matchingNoteIds.compactMap { id in records.first(where: { $0.id == id }) }
	if matchedRecords.isEmpty {
		print("No call recordings found matching '\(query)'.")
		return
	}

	print("Found \(matchedRecords.count) recording(s) matching '\(query)':\n")

	for r in matchedRecords {
		let id = r.id
		var matchedSnippets: [String] = segMatchesByNote[id] ?? []

		if matchedSnippets.isEmpty {
			let segs = getCachedSegments(recordId: id)
			let qLower = cleanQuery.lowercased()
			for s in segs {
				if s.text.lowercased().contains(qLower) {
					let spk = s.speaker.isEmpty ? "" : "(\(s.speaker)) "
					matchedSnippets.append("At [\(formatTime(s.startTime))] \(spk)\"\(s.text)\"")
				}
			}
		}

		if matchedSnippets.isEmpty {
			// Find snippet in full transcript
			if let t = r.transcript {
				let tLower = t.lowercased()
				if let range = tLower.range(of: cleanQuery.lowercased()) {
					let start = t.index(range.lowerBound, offsetBy: -30, limitedBy: t.startIndex) ?? t.startIndex
					let end = t.index(range.upperBound, offsetBy: 60, limitedBy: t.endIndex) ?? t.endIndex
					matchedSnippets.append("...\"" + t[start..<end].replacingOccurrences(of: "\n", with: " ") + "\"...")
				}
			}
		}

		print("[\(r.id)] \(formatDate(r.createdAt)) | \(r.title) (\(formatDuration(r.durationSeconds)))")
		if matchedSnippets.isEmpty {
			print("      Matched Title: \(r.title)\n")
		} else {
			for snip in matchedSnippets.prefix(3) {
				print("      \(snip)")
			}
			print("")
		}
	}

	if untranscribedCount > 0 {
		print("Note: \(untranscribedCount) other recording(s) are not yet transcribed. Run `callvault sync` to index all recordings.")
	}
}

// MARK: - Audio Clipping & Excerpting

func clipCall(target: String, startTimeStr: String?, endTimeStr: String?, durationSec: Double?, matchWord: String?, padSec: Double?, outPath: String?) {
	let records = fetchCallRecords()
	guard let r = findCallRecord(target: target, in: records) else {
		fputs("Error: Call recording '\(target)' not found.\n", stderr)
		exit(1)
	}

	guard let src = r.localAudioPath, FileManager.default.fileExists(atPath: src) else {
		fputs("Error: Master audio file not found on disk for call [\(r.id)].\n", stderr)
		exit(1)
	}

	let totalDuration = r.durationSeconds ?? 3600.0
	var finalStart: Double = 0.0
	var finalEnd: Double = min(totalDuration, 30.0)

	let padding = padSec ?? 6.0

	// If match word provided, locate matching segment
	if let match = matchWord, !match.isEmpty {
		var matched = false
		if let db = getTranscriptDB() {
			let sanitized = sanitizeFtsQuery(match)
			let matchSQL = "SELECT start_time, end_time FROM transcript_segments_fts WHERE note_id = ? AND transcript_segments_fts MATCH ? ORDER BY start_time ASC LIMIT 1;"
			var stmt: OpaquePointer?
			if sqlite3_prepare_v2(db, matchSQL, -1, &stmt, nil) == SQLITE_OK {
				sqlite3_bind_int64(stmt, 1, r.id)
				sqlite3_bind_text(stmt, 2, (sanitized as NSString).utf8String, -1, nil)
				if sqlite3_step(stmt) == SQLITE_ROW {
					let st = sqlite3_column_double(stmt, 0)
					let et = sqlite3_column_double(stmt, 1)
					finalStart = max(0.0, st - padding)
					finalEnd = min(totalDuration, et + padding)
					print("Matched \"\(match)\" at [\(formatTime(st)) - \(formatTime(et))].")
					matched = true
				}
				sqlite3_finalize(stmt)
			}
			sqlite3_close(db)
		}

		if !matched {
			let segs = getCachedSegments(recordId: r.id)
			if let found = segs.first(where: { $0.text.lowercased().contains(match.lowercased()) }) {
				finalStart = max(0.0, found.startTime - padding)
				finalEnd = min(totalDuration, found.endTime + padding)
				print("Matched \"\(match)\" at [\(formatTime(found.startTime)) - \(formatTime(found.endTime))].")
			} else {
				print("Notice: Word \"\(match)\" not found in segments. Using standard start/end.")
			}
		}
	}

	if let s = startTimeStr, let parsedS = parseTime(s) {
		finalStart = max(0.0, parsedS)
	}

	if let e = endTimeStr, let parsedE = parseTime(e) {
		finalEnd = min(totalDuration, parsedE)
	} else if let dur = durationSec {
		finalEnd = min(totalDuration, finalStart + dur)
	}

	if finalEnd <= finalStart {
		fputs("Error: End time (\(finalEnd)s) must be greater than start time (\(finalStart)s).\n", stderr)
		exit(1)
	}

	let df = DateFormatter()
	df.dateFormat = "yyyy-MM-dd"
	let safeTitle = r.title.replacingOccurrences(of: " ", with: "_").components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "_-"))).joined()
	let srcExt = (src as NSString).pathExtension.lowercased()
	let clipExt = srcExt.isEmpty ? "m4a" : srcExt
	let defaultFilename = "\(df.string(from: r.createdAt))_\(safeTitle)_\(r.id)_clip_\(formatTime(finalStart).replacingOccurrences(of: ":", with: "m"))s-\(formatTime(finalEnd).replacingOccurrences(of: ":", with: "m"))s.\(clipExt)"

	let destPath: String
	if let out = outPath {
		let expanded = (out as NSString).expandingTildeInPath
		var isDir: ObjCBool = false
		if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue {
			destPath = (expanded as NSString).appendingPathComponent(defaultFilename)
		} else {
			destPath = expanded
		}
	} else {
		let downloads = ("~/Downloads" as NSString).expandingTildeInPath
		destPath = (downloads as NSString).appendingPathComponent(defaultFilename)
	}

	try? FileManager.default.removeItem(atPath: destPath)

	print("Clipping [\(formatTime(finalStart)) -> \(formatTime(finalEnd))] (\(formatTime(finalEnd - finalStart))) from [\(r.id)] \(r.title)...")

	// Cut losslessly via ffmpeg passthrough if available, otherwise AVAssetExportSession
	let ffmpegBin = "/opt/homebrew/bin/ffmpeg"
	if FileManager.default.fileExists(atPath: ffmpegBin) {
		let proc = Process()
		proc.executableURL = URL(fileURLWithPath: ffmpegBin)
		proc.standardInput = FileHandle.nullDevice
		proc.arguments = [
			"-nostdin",
			"-ss", String(format: "%.2f", finalStart),
			"-to", String(format: "%.2f", finalEnd),
			"-i", src,
			"-c", "copy",
			destPath,
			"-y",
			"-loglevel", "error"
		]
		try? proc.run()
		proc.waitUntilExit()
		if proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: destPath) {
			print("Exported audio clip to: \(destPath)")
			return
		}
	}

	// Fallback to AVAssetExportSession
	let destExt = ((destPath as NSString).pathExtension).lowercased()
	let outputType: AVFileType?
	switch destExt {
	case "m4a": outputType = .m4a
	case "mov": outputType = .mov
	default: outputType = nil
	}
	guard let outputType else {
		fputs("Error: AVAssetExportSession fallback cannot write '.\(destExt)' clips. Install ffmpeg to clip non-.m4a recordings.\n", stderr)
		exit(1)
	}
	let asset = AVURLAsset(url: URL(fileURLWithPath: src))
	guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
		fputs("Error: Could not initialize AVAssetExportSession.\n", stderr)
		exit(1)
	}
	session.outputURL = URL(fileURLWithPath: destPath)
	session.outputFileType = outputType
	let startCM = CMTime(seconds: finalStart, preferredTimescale: 44100)
	let durCM = CMTime(seconds: finalEnd - finalStart, preferredTimescale: 44100)
	session.timeRange = CMTimeRange(start: startCM, duration: durCM)

	var done = false
	session.exportAsynchronously { done = true }
	let deadline = Date().addingTimeInterval(10.0)
	while !done && Date() < deadline {
		RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
	}

	if FileManager.default.fileExists(atPath: destPath) {
		print("Exported audio clip to: \(destPath)")
	} else {
		fputs("Error: Audio clipping failed.\n", stderr)
		exit(1)
	}
}

// MARK: - Sync & Backup

func emitInfluxHeartbeat(status: Int, totalCalls: Int, transcribedCount: Int, backedUpCount: Int, audioSizeMB: Double, durationSec: Double) -> Bool {
	let config = loadEnvFile(at: influxEnvPath)
	guard !config.isEmpty else {
		return false
	}

	guard let baseURL = config["INFLUX_URL"],
		  let org = config["INFLUX_ORG"],
		  let bucket = config["INFLUX_BUCKET"],
		  let token = config["INFLUX_TOKEN"],
		  var comps = URLComponents(string: baseURL) else {
		return false
	}

	comps.queryItems = [
		URLQueryItem(name: "org", value: org),
		URLQueryItem(name: "bucket", value: bucket),
		URLQueryItem(name: "precision", value: "s")
	]
	guard let url = comps.url else { return false }

	let rawHost = config["INFLUX_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines)
	let hostTag = (rawHost?.isEmpty == false ? rawHost! : ProcessInfo.processInfo.hostName)
		.replacingOccurrences(of: " ", with: "_")
		.replacingOccurrences(of: ",", with: "_")
		.replacingOccurrences(of: "=", with: "_")

	let payload = String(
		format: "client_sync,host=\(hostTag),task=\(appName) status=%di,duration_sec=%.2f,total_calls=%di,transcribed_count=%di,backed_up_count=%di,audio_size_mb=%.2f",
		status, durationSec, totalCalls, transcribedCount, backedUpCount, audioSizeMB
	)

	var request = URLRequest(url: url, timeoutInterval: 10.0)
	request.httpMethod = "POST"
	request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
	request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
	request.httpBody = payload.data(using: .utf8)

	for attempt in 1...3 {
		let sem = DispatchSemaphore(value: 0)
		var ok = false
		let task = URLSession.shared.dataTask(with: request) { _, response, _ in
			if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
				ok = true
			}
			sem.signal()
		}
		task.resume()
		_ = sem.wait(timeout: .now() + 12.0)
		if ok { return true }
		if attempt < 3 {
			Thread.sleep(forTimeInterval: 5.0)
		}
	}
	return false
}

func notesDatabaseFingerprint() -> (mtime: TimeInterval, size: Int64) {
	let fm = FileManager.default
	var maxMtime: TimeInterval = 0
	var totalSize: Int64 = 0
	for suffix in ["", "-wal", "-shm"] {
		let path = notesDBPath + suffix
		if let attrs = try? fm.attributesOfItem(atPath: path) {
			if let m = attrs[.modificationDate] as? Date {
				maxMtime = max(maxMtime, m.timeIntervalSince1970)
			}
			if let sz = attrs[.size] as? Int64 {
				totalSize += sz
			}
		}
	}
	return (maxMtime, totalSize)
}

func wakeAppleNotesIfNeeded() -> Bool {
	if ProcessInfo.processInfo.environment["CALLVAULT_NOTES_DIR"] != nil {
		return false
	}
	if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").isEmpty {
		return false
	}

	print("Apple Notes is not running; launching silently in background to sync iCloud...")
	let before = notesDatabaseFingerprint()

	let proc = Process()
	proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
	proc.arguments = ["-g", "-j", "-a", "Notes"]
	do {
		try proc.run()
		proc.waitUntilExit()
	} catch {
		fputs("Warning: Failed to launch Apple Notes: \(error.localizedDescription)\n", stderr)
		return false
	}

	// Wait at least 5s for CloudKit check, extending while NoteStore.sqlite* is actively updating (up to 30s).
	let minWait = 5
	let settleThreshold = 4
	let maxWait = 30
	var last = before
	var quietSeconds = 0

	for elapsed in 1...maxWait {
		Thread.sleep(forTimeInterval: 1.0)
		let current = notesDatabaseFingerprint()
		if current.mtime != last.mtime || current.size != last.size {
			last = current
			quietSeconds = 0
		} else {
			quietSeconds += 1
		}
		if elapsed >= minWait && quietSeconds >= settleThreshold {
			break
		}
	}

	return true
}

func terminateAppleNotesIfLaunched(_ didLaunch: Bool) {
	guard didLaunch else { return }
	for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes") {
		app.terminate()
	}
}

func canonicalPath(_ path: String) -> String {
	URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
}

func isPathInsideDirectory(_ path: String, directory: String) -> Bool {
	let dirPath = canonicalPath(directory)
	let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
	return canonicalPath(path).hasPrefix(prefix)
}

// Copy each recording's audio (and, when opted in, its paired .MOV) into the
// backup folder. Idempotent: existing destinations are left alone, and sources
// that already live under the backup dir (e.g. backup-dir == source-dir) are
// never copied.
public func backupRecordMedia(records: [CallRecord], backupDir: String, audioDir: String, includeMov: Bool = false) -> (copied: Int, audioBytes: Int64) {
	let df = DateFormatter()
	df.dateFormat = "yyyy-MM-dd_HHmm"
	let recordsPerNote = Dictionary(grouping: records, by: { $0.noteId }).mapValues { $0.count }
	var copied = 0
	var audioBytes: Int64 = 0

	for r in records {
		guard let src = r.localAudioPath, FileManager.default.fileExists(atPath: src) else { continue }
		if isPathInsideDirectory(src, directory: backupDir) { continue }
		if let attrs = try? FileManager.default.attributesOfItem(atPath: src),
		   let sz = attrs[.size] as? Int64 {
			audioBytes += sz
		}
		let dateStr = df.string(from: r.createdAt)
		let safeTitle = r.title.replacingOccurrences(of: " ", with: "_").components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "_-"))).joined()
		let isMulti = (recordsPerNote[r.noteId] ?? 1) > 1
		let legacyFilename = "\(dateStr)_\(safeTitle)_\(r.noteId).m4a"
		let legacyPath = (audioDir as NSString).appendingPathComponent(legacyFilename)
		// Keep the source's real extension (a lone .MOV record must not be
		// renamed to .m4a in the backup); for Notes .m4a files this is
		// identical to the legacy naming.
		let srcExt = (src as NSString).pathExtension
		let destFilename = isMulti ? "\(dateStr)_\(safeTitle)_\(r.noteId)_\(r.id).\(srcExt)" : "\(dateStr)_\(safeTitle)_\(r.noteId).\(srcExt)"
		let destPath = (audioDir as NSString).appendingPathComponent(destFilename)

		func copyOnce(_ from: String, _ to: String) {
			guard !FileManager.default.fileExists(atPath: to) else { return }
			do {
				try FileManager.default.copyItem(atPath: from, toPath: to)
				copied += 1
			} catch {
				fputs("Error copying \(from) to \(to): \(error.localizedDescription)\n", stderr)
			}
		}

		if !FileManager.default.fileExists(atPath: destPath) && (isMulti || !FileManager.default.fileExists(atPath: legacyPath)) {
			copyOnce(src, destPath)
		}

		// The paired .MOV is opt-in: iOS exposes no export for it, but copying
		// every raw capture doubles backup size by default.
		if includeMov, let mov = r.localMovPath,
		   canonicalPath(mov) != canonicalPath(src),
		   !isPathInsideDirectory(mov, directory: backupDir),
		   FileManager.default.fileExists(atPath: mov) {
			let movExt = (mov as NSString).pathExtension
			let movBase = (destFilename as NSString).deletingPathExtension
			let movDest = (audioDir as NSString).appendingPathComponent(movBase + "." + (movExt.isEmpty ? "MOV" : movExt))
			copyOnce(mov, movDest)
		}
	}
	return (copied, audioBytes)
}

func syncCalls(backupDir: String?, force: Bool, wakeNotes: Bool, includeMov: Bool) {
	let startClock = Date()
	let logDF = DateFormatter()
	logDF.dateFormat = "yyyy-MM-dd HH:mm:ss"

	print("[\(logDF.string(from: startClock))] === Call Recordings Sync & Backup ===")
	ensureLocalDatabase()

	let sourceMode = resolveSourceMode()
	// Folder-only setups have no Notes database; launching Notes would serve no purpose.
	let didLaunchNotes = (wakeNotes && sourceMode != .folder && FileManager.default.fileExists(atPath: notesDBPath)) ? wakeAppleNotesIfNeeded() : false
	defer { terminateAppleNotesIfLaunched(didLaunchNotes) }

	let records = fetchCallRecords()
	let usingFolder = sourceMode == .folder || (sourceMode == .auto && !FileManager.default.fileExists(atPath: notesDBPath))
	if usingFolder {
		print("Total recordings in source folder: \(records.count)")
	} else {
		print("Total recordings in Apple Notes: \(records.count)")
	}

	var transcribedCount = 0
	for r in records {
		if force || r.transcript == nil || r.transcript!.isEmpty {
			guard let audioPath = r.localAudioPath else { continue }
			print("[\(r.id)] Transcribing \"\(r.title)\" (\(formatDuration(r.durationSeconds)))...", terminator: " ")
			fflush(stdout)
			if let res = transcribeWithEngine(engine: resolveDefaultEngine(), filePath: audioPath, movPath: r.localMovPath, duration: r.durationSeconds, lang: resolveDefaultLanguage()) {
				saveCachedTranscript(
					recordId: r.id,
					noteUUID: r.noteUUID,
					mediaUUID: r.mediaUUID ?? "",
					title: r.title,
					dateStr: formatDate(r.createdAt),
					duration: r.durationSeconds ?? 0,
					transcript: res.transcript,
					segments: res.segments,
					language: res.language
				)
				transcribedCount += 1
				print("done.")
			} else {
				print("failed.")
			}
		}
	}

	let targetBackupBase: String
	if let custom = backupDir, !custom.isEmpty {
		targetBackupBase = (custom as NSString).expandingTildeInPath
	} else if let defaultBackup = resolveDefaultBackupDir() {
		targetBackupBase = defaultBackup
	} else {
		print("Notice: No backup directory configured (transcriptions saved locally).")
		print("Set one with: callvault config backup-dir <dir>")
		let elapsed = Date().timeIntervalSince(startClock)
		_ = emitInfluxHeartbeat(status: 0, totalCalls: records.count, transcribedCount: transcribedCount, backedUpCount: 0, audioSizeMB: 0.0, durationSec: elapsed)
		print("[\(logDF.string(from: Date()))] Sync finished with warnings (\(String(format: "%.2f", elapsed))s).")
		return
	}

	let audioDir = (targetBackupBase as NSString).appendingPathComponent("audio")
	try? FileManager.default.createDirectory(atPath: audioDir, withIntermediateDirectories: true, attributes: nil)

	let backupResult = backupRecordMedia(records: records, backupDir: targetBackupBase, audioDir: audioDir, includeMov: includeMov)
	let backedUpCount = backupResult.copied
	let totalAudioBytes = backupResult.audioBytes

	let destDBPath = (targetBackupBase as NSString).appendingPathComponent("transcripts.sqlite")
	var snapshotSuccess = false
	if let localDB = getTranscriptDB() {
		snapshotSuccess = backupDatabase(sourceDB: localDB, destPath: destDBPath)
		sqlite3_close(localDB)
	}

	let audioSizeMB = Double(totalAudioBytes) / (1024.0 * 1024.0)
	let elapsed = Date().timeIntervalSince(startClock)
	let overallStatus = (records.count > 0 && snapshotSuccess) ? 1 : 0
	let hasInfluxConfig = FileManager.default.fileExists(atPath: influxEnvPath)
	let telemetrySent = hasInfluxConfig ? emitInfluxHeartbeat(
		status: overallStatus,
		totalCalls: records.count,
		transcribedCount: transcribedCount,
		backedUpCount: backedUpCount,
		audioSizeMB: audioSizeMB,
		durationSec: elapsed
	) : false

	print("")
	print("Summary:")
	print("  - Transcribed:       \(transcribedCount) new call(s)")
	if includeMov {
		print("  - Media backed up:   \(backedUpCount) new file(s) (.m4a + .MOV) -> \(audioDir)")
	} else {
		print("  - Audio backed up:   \(backedUpCount) new audio file(s) -> \(audioDir)")
	}
	print("  - Database snapshot: \(snapshotSuccess ? "Updated -> \(destDBPath)" : "Failed")")
	if hasInfluxConfig {
		print("  - Telemetry:         \(telemetrySent ? "Sent to InfluxDB" : "Failed (unreachable)")")
	}
	print("[\(logDF.string(from: Date()))] Sync complete (\(String(format: "%.2f", elapsed))s).")
}

func exportCall(target: String, outDestination: String?) {
	let records = fetchCallRecords()
	guard let r = findCallRecord(target: target, in: records) else {
		fputs("Error: Call recording '\(target)' not found.\n", stderr)
		exit(1)
	}

	guard let src = r.localAudioPath, FileManager.default.fileExists(atPath: src) else {
		fputs("Error: Audio file not found on disk for recording [\(r.id)].\n", stderr)
		exit(1)
	}

	let df = DateFormatter()
	df.dateFormat = "yyyy-MM-dd_HHmm"
	let safeTitle = r.title.replacingOccurrences(of: " ", with: "_").components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "_-"))).joined()
	let srcExt = (src as NSString).pathExtension
	let defaultName = "\(df.string(from: r.createdAt))_\(safeTitle)_\(r.id).\(srcExt.isEmpty ? "m4a" : srcExt)"

	let destPath: String
	if let out = outDestination {
		let expanded = (out as NSString).expandingTildeInPath
		var isDir: ObjCBool = false
		if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue {
			destPath = (expanded as NSString).appendingPathComponent(defaultName)
		} else {
			destPath = expanded
		}
	} else {
		destPath = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(defaultName)
	}

	do {
		if FileManager.default.fileExists(atPath: destPath) {
			try FileManager.default.removeItem(atPath: destPath)
		}
		try FileManager.default.copyItem(atPath: src, toPath: destPath)
		print("Exported audio to: \(destPath)")
	} catch {
		fputs("Error copying file to \(destPath): \(error.localizedDescription)\n", stderr)
		exit(1)
	}
}

func playCall(target: String) {
	let records = fetchCallRecords()
	guard let r = findCallRecord(target: target, in: records) else {
		fputs("Error: Call recording '\(target)' not found.\n", stderr)
		exit(1)
	}

	guard let path = r.localAudioPath, FileManager.default.fileExists(atPath: path) else {
		fputs("Error: Audio file not found on disk for recording [\(r.id)].\n", stderr)
		exit(1)
	}

	print("Playing: [\(r.id)] \(r.title) (\(formatDuration(r.durationSeconds))) via afplay...")
	let proc = Process()
	proc.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
	proc.arguments = [path]
	try? proc.run()
	proc.waitUntilExit()
}

func openCall(target: String) {
	let records = fetchCallRecords()
	guard let r = findCallRecord(target: target, in: records) else {
		fputs("Error: Call recording '\(target)' not found.\n", stderr)
		exit(1)
	}

	let script = """
	tell application "Notes"
		activate
		try
			set targetNote to first note whose id ends with "/p\(r.noteId)"
			show targetNote
		on error
			display alert "Could not open note [\(r.noteId)]"
		end try
	end tell
	"""

	var error: NSDictionary?
	if let appleScript = NSAppleScript(source: script) {
		appleScript.executeAndReturnError(&error)
		if let err = error {
			fputs("AppleScript error: \(err)\n", stderr)
		} else {
			print("Opened call recording [\(r.id)] (note \(r.noteId)) in Apple Notes.")
		}
	}
}

// MARK: - Usage & Main

func printUsage() {
	let usage = """
	callvault - CLI to access, transcribe, search, clip, and backup iPhone call recordings

	Usage:
	  callvault [list] [options]
	  callvault read <id|title> [-t|--transcribe] [--json]
	  callvault search "<query>" [-t|--transcribe]
	  callvault clip <id> [clip-options]
	  callvault sync [--backup-dir <dir>] [--force] [--no-wake-notes] [--include-mov]
	  callvault config [backup-dir <dir>|backup-mov <true|false>|source-dir <dir>|source|engine|lang <val>|--unset]
	  callvault transcribe <id|--all> [--lang <code>] [--engine apple|mlx-whisper] [--force]
	  callvault export <id> [--out <dir|file>]
	  callvault play <id>
	  callvault open <id>

	Commands:
	  list          List call recordings with date, duration, size, and transcripts (default)
	  read          View full metadata, audio path, and timestamped/diarized transcript
	  search        FTS5 full-text search with Porter stemming across all calls and transcripts
	  clip          Cut lossless audio excerpts by timestamps or matching keyword to ~/Downloads
	  sync          Daily sync: transcribe new calls, backup audio and database snapshot to backup-dir
	  config        View or set persistent settings in ~/.config/callvault/config.env
	  transcribe    Transcribe call recording audio locally (Apple Speech or mlx-whisper)
	  export        Copy the master recording .m4a audio file to a folder or file path
	  play          Play the recording audio directly in terminal via native macOS afplay
	  open          Reveal and open the recording note in the macOS Notes application

	Clip Options:
	  --start <time>   Start timestamp in MM:SS (e.g. 01:30) or seconds (default: 00:00)
	  --end <time>     End timestamp in MM:SS (e.g. 02:00) or seconds
	  --duration <sec> Duration of clip from start (e.g. 20)
	  --match "<word>" Automatically locate matching spoken phrase and clip around it
	  --pad <sec>      Padding in seconds before and after match (default: 6s)
	  --out <path>     Destination folder or filepath (default: ~/Downloads)

	List & Filter Options:
	  --today       Filter to calls recorded today
	  --yesterday   Filter to calls recorded yesterday
	  --since <N>d  Filter to calls recorded in the last N days (e.g. --since 7d)
	  --limit <N>   Number of calls to list (default: 10)
	  --all         Include all call recordings (no limit)
	  --json        Output in structured JSON format

	Options:
	  -t, --transcribe Auto-transcribe recording on-the-fly if not already cached
	  --force          Force re-transcription or re-backup even if already cached
	  --lang <code>    Language code for speech recognition (e.g. ru, en-US; default: auto)
	  --engine <name>  Transcription engine: apple (default) or mlx-whisper
	  --backup-dir <d> Backup destination folder (overrides config.env / CALLVAULT_BACKUP_DIR)
	  --no-wake-notes  Skip launching Apple Notes in the background before syncing
	  --include-mov    Also back up paired .MOV dual-track captures in sync
	  --out <path>     Output folder or filepath for export (default: current directory)
	  --version, -v    Show version information
	  --help, -h       Show this help message

	Examples:
	  callvault
	  callvault list --today
	  callvault read 622 -t
	  callvault search "policy number"
	  callvault clip 622 --start 01:15 --end 02:30
	  callvault clip 622 --match "disclaimer" --pad 8
	  callvault sync
	  callvault play 622
	"""
	print(usage)
}

public func callvaultMain() {
	let args = CommandLine.arguments

	if args.contains("--help") || args.contains("-h") {
		printUsage()
		return
	}

	if args.contains("--version") || args.contains("-v") {
		print("\(appName) \(appVersion)")
		return
	}

	ensureLocalDatabase()

	if args.count <= 1 {
		listCalls(limit: 10, includeAll: false, dateFilter: .none, jsonOutput: false)
		return
	}

	let sub = args[1]
	switch sub {
	case "list":
		var limit: Int? = nil
		var includeAll = false
		var jsonOutput = false
		var dateFilter: DateFilter = .none
		var i = 2
		while i < args.count {
			if args[i] == "--limit" && i + 1 < args.count {
				limit = Int(args[i + 1])
				i += 1
			} else if args[i] == "--all" {
				includeAll = true
			} else if args[i] == "--json" {
				jsonOutput = true
			} else if args[i] == "--today" {
				dateFilter = .today
			} else if args[i] == "--yesterday" {
				dateFilter = .yesterday
			} else if args[i] == "--since" && i + 1 < args.count {
				let raw = args[i + 1].lowercased().replacingOccurrences(of: "d", with: "")
				if let d = Int(raw) {
					dateFilter = .sinceDays(d)
				}
				i += 1
			}
			i += 1
		}
		listCalls(limit: limit, includeAll: includeAll, dateFilter: dateFilter, jsonOutput: jsonOutput)

	case "read":
		guard args.count >= 3 else {
			fputs("Usage: callvault read <id|title> [-t|--transcribe] [--json]\n", stderr)
			exit(1)
		}
		let target = args[2]
		let jsonOutput = args.contains("--json")
		let autoTranscribe = args.contains("-t") || args.contains("--transcribe")
		readCall(target: target, autoTranscribe: autoTranscribe, jsonOutput: jsonOutput)

	case "search":
		guard args.count >= 3 else {
			fputs("Usage: callvault search \"<query>\" [-t|--transcribe]\n", stderr)
			exit(1)
		}
		let query = args[2]
		let autoTranscribe = args.contains("-t") || args.contains("--transcribe")
		searchCalls(query: query, autoTranscribe: autoTranscribe)

	case "clip":
		guard args.count >= 3 else {
			fputs("Usage: callvault clip <id|title> [--start <time>] [--end <time>] [--match <word>] [--pad <sec>] [--out <dest>]\n", stderr)
			exit(1)
		}
		let target = args[2]
		var startTime: String? = nil
		var endTime: String? = nil
		var durationSec: Double? = nil
		var matchWord: String? = nil
		var padSec: Double? = nil
		var outPath: String? = nil
		var i = 3
		while i < args.count {
			if args[i] == "--start" && i + 1 < args.count {
				startTime = args[i + 1]
				i += 1
			} else if args[i] == "--end" && i + 1 < args.count {
				endTime = args[i + 1]
				i += 1
			} else if args[i] == "--duration" && i + 1 < args.count {
				durationSec = Double(args[i + 1])
				i += 1
			} else if args[i] == "--match" && i + 1 < args.count {
				matchWord = args[i + 1]
				i += 1
			} else if args[i] == "--pad" && i + 1 < args.count {
				padSec = Double(args[i + 1])
				i += 1
			} else if (args[i] == "--out" || args[i] == "-o") && i + 1 < args.count {
				outPath = args[i + 1]
				i += 1
			}
			i += 1
		}
		clipCall(target: target, startTimeStr: startTime, endTimeStr: endTime, durationSec: durationSec, matchWord: matchWord, padSec: padSec, outPath: outPath)

	case "sync":
		var backupDir: String? = nil
		var force = false
		var wakeNotes = true
		var includeMovFlag = false
		var i = 2
		while i < args.count {
			if (args[i] == "--backup-dir" || args[i] == "-b") && i + 1 < args.count {
				backupDir = args[i + 1]
				i += 1
			} else if args[i] == "--force" {
				force = true
			} else if args[i] == "--no-wake-notes" {
				wakeNotes = false
			} else if args[i] == "--include-mov" {
				includeMovFlag = true
			}
			i += 1
		}
		syncCalls(backupDir: backupDir, force: force, wakeNotes: wakeNotes, includeMov: includeMovFlag || resolveBackupMov())

	case "config":
		handleConfig(args: args)

	case "transcribe":
		guard args.count >= 3 else {
			fputs("Usage: callvault transcribe <id|--all> [--lang <code>] [--engine apple|mlx-whisper] [--force]\n", stderr)
			exit(1)
		}
		let target = args[2]
		var lang: String? = resolveDefaultLanguage()
		var engine = resolveDefaultEngine()
		var force = false
		var i = 3
		while i < args.count {
			if (args[i] == "--lang" || args[i] == "-l") && i + 1 < args.count {
				lang = args[i + 1]
				i += 1
			} else if (args[i] == "--engine" || args[i] == "-e") && i + 1 < args.count {
				engine = args[i + 1]
				i += 1
			} else if args[i] == "--force" {
				force = true
			}
			i += 1
		}
		transcribeCall(target: target, lang: lang, engine: engine, force: force)

	case "export":
		guard args.count >= 3 else {
			fputs("Usage: callvault export <id> [--out <dir|file>]\n", stderr)
			exit(1)
		}
		let target = args[2]
		var outDest: String? = nil
		var i = 3
		while i < args.count {
			if (args[i] == "--out" || args[i] == "-o") && i + 1 < args.count {
				outDest = args[i + 1]
				i += 1
			}
			i += 1
		}
		exportCall(target: target, outDestination: outDest)

	case "play":
		guard args.count >= 3 else {
			fputs("Usage: callvault play <id>\n", stderr)
			exit(1)
		}
		playCall(target: args[2])

	case "open":
		guard args.count >= 3 else {
			fputs("Usage: callvault open <id>\n", stderr)
			exit(1)
		}
		openCall(target: args[2])

	default:
		if Int(sub) != nil {
			let autoTranscribe = args.contains("-t") || args.contains("--transcribe")
			readCall(target: sub, autoTranscribe: autoTranscribe, jsonOutput: args.contains("--json"))
		} else {
			fputs("Unknown command: '\(sub)'. Run 'callvault --help' for usage.\n", stderr)
			exit(1)
		}
	}
}
