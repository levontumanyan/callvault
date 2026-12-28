import Foundation
import CallVaultCore

// ============================================================================
// callvault-tests — dependency-free harness for CallVaultCore.
// Runs on Command Line Tools only, exits non-zero on any failure.
//
// Run: swift run callvault-tests
// ============================================================================

// MARK: - Assertion helpers

var failures: [String] = []

func check(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
	if !condition { failures.append("\(message) (\(file):\(line))") }
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: String = #file, line: Int = #line) {
	if actual != expected {
		failures.append("\(message): expected \(expected), got \(actual) (\(file):\(line))")
	}
}

func checkApprox(_ actual: Double?, _ expected: Double, _ tolerance: Double, _ message: String, file: String = #file, line: Int = #line) {
	guard let actual else {
		failures.append("\(message): expected ≈\(expected), got nil (\(file):\(line))")
		return
	}
	if abs(actual - expected) > tolerance {
		failures.append("\(message): expected \(expected)±\(tolerance), got \(actual) (\(file):\(line))")
	}
}

// MARK: - Fixtures

var root: String = ""

func makeFixture() {
	root = FileManager.default.temporaryDirectory
		.appendingPathComponent("callvault-tests-\(UUID().uuidString)").path
	try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
}

func destroyFixture() {
	try? FileManager.default.removeItem(atPath: root)
}

@discardableResult
func touch(_ name: String, contents: Data = Data("x".utf8), mtime: Date? = nil) -> String {
	let path = (root as NSString).appendingPathComponent(name)
	try? FileManager.default.createDirectory(
		atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
	FileManager.default.createFile(atPath: path, contents: contents)
	if let mtime {
		try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path)
	}
	return path
}

/// Synthesizes a valid 16-bit PCM WAV (silence) so duration probing works.
func makeWav(at path: String, seconds: Double, channels: Int, sampleRate: Int = 44100) throws {
	let samples = Int(seconds * Double(sampleRate))
	let dataSize = samples * channels * 2
	var data = Data()

	func append(_ bytes: [UInt8]) { data.append(contentsOf: bytes) }
	func appendLE16(_ v: UInt16) {
		var little = v.littleEndian
		data.append(contentsOf: withUnsafeBytes(of: &little) { Data($0) })
	}
	func appendLE32(_ v: UInt32) {
		var little = v.littleEndian
		data.append(contentsOf: withUnsafeBytes(of: &little) { Data($0) })
	}

	append(Array("RIFF".utf8))
	appendLE32(UInt32(36 + dataSize))
	append(Array("WAVE".utf8))
	append(Array("fmt ".utf8))
	appendLE32(16)
	appendLE16(1)                                  // PCM
	appendLE16(UInt16(channels))
	appendLE32(UInt32(sampleRate))
	appendLE32(UInt32(sampleRate * channels * 2))  // byte rate
	appendLE16(UInt16(channels * 2))               // block align
	appendLE16(16)                                 // bits per sample
	append(Array("data".utf8))
	appendLE32(UInt32(dataSize))
	data.append(Data(count: dataSize))             // silence

	try data.write(to: URL(fileURLWithPath: path))
}

func noTranscript(_ id: Int64) -> String? { nil }

func noTranscriptLegacy(_ id: Int64, _ mediaUUID: String?) -> String? { nil }

func missingConfig() -> String {
	(root as NSString).appendingPathComponent("missing.env")
}

// MARK: - Source mode (config source auto|notes|folder)

func testSourceModeParsesNilAsAuto() {
	checkEqual(resolveSourceMode(env: [:], configPath: missingConfig()), SourceMode.auto, "unset source mode must be auto")
}

func testSourceModeParsesNotesAndFolder() {
	checkEqual(resolveSourceMode(env: ["CALLVAULT_SOURCE": "notes"], configPath: missingConfig()), SourceMode.notes, "notes must parse")
	checkEqual(resolveSourceMode(env: ["CALLVAULT_SOURCE": "folder"], configPath: missingConfig()), SourceMode.folder, "folder must parse")
}

func testSourceModeCaseInsensitive() {
	checkEqual(resolveSourceMode(env: ["CALLVAULT_SOURCE": "AUTO"], configPath: missingConfig()), SourceMode.auto, "mode must be case-insensitive")
}

func testSourceModeInvalidFallsBackToAuto() {
	checkEqual(resolveSourceMode(env: ["CALLVAULT_SOURCE": "bogus"], configPath: missingConfig()), SourceMode.auto, "invalid mode must fall back to auto")
}

func testSourceModeFromConfigFile() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "CALLVAULT_SOURCE=folder\n".write(toFile: cfg, atomically: true, encoding: .utf8)
	checkEqual(resolveSourceMode(env: [:], configPath: cfg), SourceMode.folder, "config file mode must be used")
}

func testSourceModeEnvPrecedesConfigFile() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "CALLVAULT_SOURCE=folder\n".write(toFile: cfg, atomically: true, encoding: .utf8)
	checkEqual(resolveSourceMode(env: ["CALLVAULT_SOURCE": "notes"], configPath: cfg), SourceMode.notes, "env must override the config file")
}

// MARK: - Source routing (injected fetchers, no real Notes DB needed)

func makeRoutingFixtures() -> (notesDir: String, folderDir: String, notesPath: String) {
	let notesDir = (root as NSString).appendingPathComponent("notes-fixture")
	let folderDir = (root as NSString).appendingPathComponent("folder-fixture")
	try? FileManager.default.createDirectory(atPath: notesDir, withIntermediateDirectories: true)
	try? FileManager.default.createDirectory(atPath: folderDir, withIntermediateDirectories: true)
	FileManager.default.createFile(atPath: (notesDir as NSString).appendingPathComponent("from-notes.m4a"), contents: Data("n".utf8))
	FileManager.default.createFile(atPath: (folderDir as NSString).appendingPathComponent("from-folder.m4a"), contents: Data("f".utf8))
	return (notesDir, folderDir, (root as NSString).appendingPathComponent("NoteStore.sqlite"))
}

func testRoutingAutoNotesPresent() {
	let (notesDir, folderDir, notesPath) = makeRoutingFixtures()
	FileManager.default.createFile(atPath: notesPath, contents: Data("db".utf8))
	let records = fetchCallRecords(
		notesDBPath: notesPath,
		sourceDir: folderDir,
		sourceMode: .auto,
		transcriptFor: noTranscriptLegacy,
		notesFetcher: { fetchFolderRecords(dir: notesDir, transcriptFor: noTranscript) },
		folderFetcher: { fetchFolderRecords(dir: $0, transcriptFor: noTranscript) })
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkEqual(records[0].title, "from-notes", "auto must pick Notes when present")
}

func testRoutingAutoNotesAbsentUsesFolder() {
	let (notesDir, folderDir, notesPath) = makeRoutingFixtures()
	let records = fetchCallRecords(
		notesDBPath: notesPath,
		sourceDir: folderDir,
		sourceMode: .auto,
		transcriptFor: noTranscriptLegacy,
		notesFetcher: { fetchFolderRecords(dir: notesDir, transcriptFor: noTranscript) },
		folderFetcher: { fetchFolderRecords(dir: $0, transcriptFor: noTranscript) })
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkEqual(records[0].title, "from-folder", "auto must fall back to the folder when Notes is absent")
}

func testRoutingNotesModeWins() {
	let (notesDir, folderDir, notesPath) = makeRoutingFixtures()
	FileManager.default.createFile(atPath: notesPath, contents: Data("db".utf8))
	let records = fetchCallRecords(
		notesDBPath: notesPath,
		sourceDir: folderDir,
		sourceMode: .notes,
		transcriptFor: noTranscriptLegacy,
		notesFetcher: { fetchFolderRecords(dir: notesDir, transcriptFor: noTranscript) },
		folderFetcher: { fetchFolderRecords(dir: $0, transcriptFor: noTranscript) })
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkEqual(records[0].title, "from-notes", "notes mode must win over a configured source-dir")
}

func testRoutingFolderModeWins() {
	let (notesDir, folderDir, notesPath) = makeRoutingFixtures()
	FileManager.default.createFile(atPath: notesPath, contents: Data("db".utf8))
	let records = fetchCallRecords(
		notesDBPath: notesPath,
		sourceDir: folderDir,
		sourceMode: .folder,
		transcriptFor: noTranscriptLegacy,
		notesFetcher: { fetchFolderRecords(dir: notesDir, transcriptFor: noTranscript) },
		folderFetcher: { fetchFolderRecords(dir: $0, transcriptFor: noTranscript) })
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkEqual(records[0].title, "from-folder", "folder mode must win even when Notes exists")
}

func testRoutingFolderModeWithoutSourceDir() {
	let (notesDir, _, notesPath) = makeRoutingFixtures()
	FileManager.default.createFile(atPath: notesPath, contents: Data("db".utf8))
	let records = fetchCallRecords(
		notesDBPath: notesPath,
		sourceDir: nil,
		sourceMode: .folder,
		transcriptFor: noTranscriptLegacy,
		notesFetcher: { fetchFolderRecords(dir: notesDir, transcriptFor: noTranscript) },
		folderFetcher: { fetchFolderRecords(dir: $0, transcriptFor: noTranscript) })
	check(records.isEmpty, "folder mode without source-dir must yield no records")
}

func testRoutingAutoNeither() {
	let (notesDir, _, notesPath) = makeRoutingFixtures()
	let records = fetchCallRecords(
		notesDBPath: notesPath,
		sourceDir: nil,
		sourceMode: .auto,
		transcriptFor: noTranscriptLegacy,
		notesFetcher: { fetchFolderRecords(dir: notesDir, transcriptFor: noTranscript) },
		folderFetcher: { fetchFolderRecords(dir: $0, transcriptFor: noTranscript) })
	check(records.isEmpty, "auto with no Notes and no source-dir must yield no records")
}

// MARK: - Test cases

func testAudioExtensionsAccepted() {
	for name in ["a.m4a", "a.M4A", "a.wav", "a.WAV", "a.mp3", "a.MP3"] {
		check(isFolderAudioFile(name), "\(name) should be an audio file")
	}
}

func testNonAudioExtensionsRejected() {
	for name in ["a.txt", "a.json", "a", "a.MOV", "a.mov", ".DS_Store"] {
		check(!isFolderAudioFile(name), "\(name) should not be an audio file")
	}
}

func testMovExtensions() {
	check(isFolderMovFile("a.MOV"), "a.MOV should be a MOV file")
	check(isFolderMovFile("a.mov"), "a.mov should be a MOV file")
	check(!isFolderMovFile("a.m4a"), "a.m4a should not be a MOV file")
	check(!isFolderMovFile("a.mp3"), "a.mp3 should not be a MOV file")
}

func testTitleStripsExtension() {
	checkEqual(folderTitle(forPath: "/x/Call with Mam❤️.m4a"), "Call with Mam❤️", "emoji title extraction")
	checkEqual(folderTitle(forPath: "/x/foo.bar.wav"), "foo.bar", "multi-dot title extraction")
}

func testRecordIDStableForSameContent() {
	let data = Data("same bytes".utf8)
	checkEqual(folderRecordID(contents: data), folderRecordID(contents: data), "same content must hash to same ID")
}

func testRecordIDDiffersForDifferentContent() {
	check(folderRecordID(contents: Data("alpha".utf8)) != folderRecordID(contents: Data("beta".utf8)),
		"different content must hash to different IDs")
}

func testRecordIDIndependentOfFilename() {
	// Renames must not re-import: ID is derived from content, not path.
	let data = Data("identical content".utf8)
	let a = touch("one.m4a", contents: data)
	let b = touch("two.m4a", contents: data)
	let idA = folderRecordID(contents: try! Data(contentsOf: URL(fileURLWithPath: a)))
	let idB = folderRecordID(contents: try! Data(contentsOf: URL(fileURLWithPath: b)))
	checkEqual(idA, idB, "rename must not change the record ID")
}

func testRecordIDNonNullForNonEmptyContent() {
	let id = folderRecordID(contents: Data("x".utf8))
	check(id != 0, "non-empty content must not hash to 0")
	check(id > 0 && id <= Int64(Int32.max), "record ID must be a short positive value")
}

func testPairMovSibling() {
	let audio = touch("x.m4a")
	let mov = touch("x.MOV")
	checkEqual(pairMovPath(forAudioPath: audio), mov, "sibling .MOV must pair")
}

func testPairMovCaseInsensitive() {
	let audio = touch("x.m4a")
	let mov = touch("x.mov")
	checkEqual(pairMovPath(forAudioPath: audio), mov, "lowercase .mov must pair")
	let upperAudio = touch("Upper.m4a")
	let lowerMov = touch("upper.MOV")
	checkEqual(pairMovPath(forAudioPath: upperAudio), lowerMov, "case-insensitive basename must pair")
}

func testPairMovMissing() {
	let audio = touch("x.m4a")
	check(pairMovPath(forAudioPath: audio) == nil, "no .MOV sibling must yield nil")
}

func testPairMovDoesNotPairDifferentBasename() {
	let audio = touch("x.m4a")
	touch("y.MOV")
	check(pairMovPath(forAudioPath: audio) == nil, "different basename must not pair")
}

func testEmptyDirectoryYieldsNoRecords() {
	check(fetchFolderRecords(dir: root, transcriptFor: noTranscript).isEmpty, "empty dir must yield no records")
}

func testNonAudioFilesIgnored() {
	touch("a.txt")
	touch(".DS_Store")
	check(fetchFolderRecords(dir: root, transcriptFor: noTranscript).isEmpty, "non-audio files must be ignored")
}

func testHiddenFilesIgnored() {
	touch(".hidden.m4a")
	check(fetchFolderRecords(dir: root, transcriptFor: noTranscript).isEmpty, "hidden files must be ignored")
}

func testScanFindsAllAudioFormats() {
	touch("a.m4a", contents: Data("a".utf8))
	touch("b.wav", contents: Data("b".utf8))
	touch("c.mp3", contents: Data("c".utf8))
	touch("d.txt")
	checkEqual(fetchFolderRecords(dir: root, transcriptFor: noTranscript).count, 3, "three audio files must be found")
}

func testRecursiveScanFindsNestedFiles() {
	touch("sub/deep/call.wav")
	checkEqual(fetchFolderRecords(dir: root, transcriptFor: noTranscript).count, 1, "nested audio must be found")
}

func testMovPairedWithAudio() {
	let audio = touch("x.m4a", contents: Data("audio".utf8))
	let mov = touch("x.MOV", contents: Data("mov".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "paired audio+MOV must be one record")
	guard records.count == 1 else { return }
	checkEqual(records[0].localAudioPath, audio, "audio path must be the .m4a")
	checkEqual(records[0].localMovPath, mov, "mov path must be the paired .MOV")
}

func testMovOnlyFileBecomesRecord() {
	let mov = touch("only.MOV")
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "lone .MOV must be one record")
	guard records.count == 1 else { return }
	checkEqual(records[0].localAudioPath, mov, "lone .MOV is its own audio")
	checkEqual(records[0].localMovPath, mov, "lone .MOV is its own diarization source")
}

func testUnpairedAudioAndMovBecomeSeparateRecords() {
	touch("a.m4a", contents: Data("a".utf8))
	touch("b.MOV", contents: Data("b".utf8))
	checkEqual(fetchFolderRecords(dir: root, transcriptFor: noTranscript).count, 2, "unpaired files must be separate records")
}

func testDuplicateContentDeduped() {
	let data = Data("same recording".utf8)
	touch("one.m4a", contents: data)
	touch("two.m4a", contents: data)
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "identical content under two names must import once")
}

func testSortNewestFirst() {
	let older = Date(timeIntervalSince1970: 1_700_000_000)
	let newer = Date(timeIntervalSince1970: 1_700_100_000)
	touch("old.wav", contents: Data("old".utf8), mtime: older)
	touch("new.wav", contents: Data("new".utf8), mtime: newer)
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 2, "both files must be found")
	guard records.count == 2 else { return }
	checkEqual(records[0].title, "new", "newest file must sort first")
	checkEqual(records[1].title, "old", "older file must sort last")
}

func testCreatedAtFromFileMtime() {
	let mtime = Date(timeIntervalSince1970: 1_700_000_000)
	touch("x.m4a", mtime: mtime)
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkApprox(records[0].createdAt.timeIntervalSince1970, mtime.timeIntervalSince1970, 1.0, "createdAt must come from file mtime")
}

func testDurationFromWav() {
	let wav = (root as NSString).appendingPathComponent("two-sec.wav")
	try! makeWav(at: wav, seconds: 2.0, channels: 1)
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkApprox(records[0].durationSeconds, 2.0, 0.15, "duration must be probed from the WAV")
}

func testTranscriptLookupUsed() {
	touch("x.m4a", contents: Data("known bytes".utf8))
	let expectedID = folderRecordID(contents: Data("known bytes".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: { id in
		checkEqual(id, expectedID, "transcript lookup must receive the content-hash ID")
		return "hello from cache"
	})
	checkEqual(records.count, 1, "one record expected")
	guard records.count == 1 else { return }
	checkEqual(records[0].transcript, "hello from cache", "cached transcript must be attached")
}

func testFallbackToFolderWhenNoNotesDB() {
	touch("a.m4a", contents: Data("a".utf8))
	touch("b.wav", contents: Data("b".utf8))
	let records = fetchCallRecords(
		notesDBPath: (root as NSString).appendingPathComponent("nonexistent.sqlite"),
		sourceDir: root,
		transcriptFor: noTranscriptLegacy)
	checkEqual(records.count, 2, "folder source must be used when Notes DB is missing")
}

func testNoRecordsWhenNoNotesAndNoSourceDir() {
	let records = fetchCallRecords(
		notesDBPath: (root as NSString).appendingPathComponent("nonexistent.sqlite"),
		sourceDir: nil,
		transcriptFor: noTranscriptLegacy)
	check(records.isEmpty, "no Notes and no source dir must yield no records")
}

func testSourceDirFromEnvExpandsTilde() {
	let dir = resolveDefaultSourceDir(
		env: ["CALLVAULT_SOURCE_DIR": "~/MyCalls"],
		configPath: (root as NSString).appendingPathComponent("missing.env"))
	checkEqual(dir, ("~/MyCalls" as NSString).expandingTildeInPath, "env value must be tilde-expanded")
}

func testSourceDirFromConfigFile() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "CALLVAULT_SOURCE_DIR=/tmp/folder-calls\n".write(toFile: cfg, atomically: true, encoding: .utf8)
	checkEqual(resolveDefaultSourceDir(env: [:], configPath: cfg), "/tmp/folder-calls", "config file value must be used")
}

func testSourceDirNilWhenUnset() {
	check(resolveDefaultSourceDir(env: [:], configPath: (root as NSString).appendingPathComponent("missing.env")) == nil,
		"unset source dir must yield nil")
}

func testSourceDirEnvPrecedesConfigFile() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "CALLVAULT_SOURCE_DIR=/from/file\n".write(toFile: cfg, atomically: true, encoding: .utf8)
	checkEqual(
		resolveDefaultSourceDir(env: ["CALLVAULT_SOURCE_DIR": "/from/env"], configPath: cfg),
		"/from/env",
		"env must override the config file")
}

func testLoadEnvFileParsesQuotesAndComments() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "# comment\nKEY=\"quoted value\"\nOTHER=plain\n".write(
		toFile: cfg, atomically: true, encoding: .utf8)
	let values = loadEnvFile(at: cfg)
	checkEqual(values["KEY"], "quoted value", "quoted values must be stripped of quotes")
	checkEqual(values["OTHER"], "plain", "plain values must parse")
	check(values["# comment"] == nil, "comments must be skipped")
}

// MARK: - Whisper language normalization

func testWhisperLangNilAndEmptyAreAutoDetect() {
	check(whisperLanguageCode(from: nil) == nil, "nil must mean auto-detect")
	check(whisperLanguageCode(from: "") == nil, "empty must mean auto-detect")
	check(whisperLanguageCode(from: "  ") == nil, "whitespace must mean auto-detect")
}

func testWhisperLangRegionSuffixStripped() {
	checkEqual(whisperLanguageCode(from: "ru-RU"), "ru", "region suffix must be stripped")
	checkEqual(whisperLanguageCode(from: "en-US"), "en", "region suffix must be stripped")
	checkEqual(whisperLanguageCode(from: "es-419"), "es", "region suffix must be stripped")
}

func testWhisperLangAliases() {
	checkEqual(whisperLanguageCode(from: "Russian"), "ru", "name alias must map")
	checkEqual(whisperLanguageCode(from: "english"), "en", "name alias must map")
}

func testWhisperLangPassThrough() {
	checkEqual(whisperLanguageCode(from: "hy"), "hy", "known short code must pass through")
	checkEqual(whisperLanguageCode(from: "zz"), "zz", "unknown code must pass through")
}

// MARK: - mlx_whisper JSON parsing (synthetic fixture, no private content)

let mlxFixtureJSON = """
{
  "text": " hello world. how are you?",
  "language": "ru",
  "segments": [
    {"id": 0, "start": 0.0, "end": 1.4, "text": " hello world.", "tokens": [], "temperature": 0.0, "avg_logprob": -0.2, "compression_ratio": 1.0, "no_speech_prob": 0.01},
    {"id": 1, "start": 1.6, "end": 2.9, "text": " how are you?", "tokens": [], "temperature": 0.0, "avg_logprob": -0.2, "compression_ratio": 1.0, "no_speech_prob": 0.01}
  ]
}
"""

func testParseMLXJSONValid() {
	guard let parsed = parseMLXWhisperJSON(Data(mlxFixtureJSON.utf8)) else {
		check(false, "valid JSON must parse")
		return
	}
	checkEqual(parsed.language, "ru", "language must be parsed")
	checkEqual(parsed.text, " hello world. how are you?", "full text must be parsed")
	checkEqual(parsed.segments.count, 2, "two segments must be parsed")
	checkEqual(parsed.segments[0].startTime, 0.0, "segment start must parse")
	checkEqual(parsed.segments[0].endTime, 1.4, "segment end must parse")
	checkEqual(parsed.segments[1].text, " how are you?", "segment text must parse")
	checkEqual(parsed.segments[0].speaker, "", "speaker must be empty before diarization")
}

func testParseMLXJSONEmptySegmentsStillReturns() {
	let json = "{\"text\": \" hi\", \"segments\": [], \"language\": \"en\"}"
	guard let parsed = parseMLXWhisperJSON(Data(json.utf8)) else {
		check(false, "text with empty segments must parse")
		return
	}
	check(parsed.segments.isEmpty, "segments must be empty")
	checkEqual(parsed.text, " hi", "text must be kept")
}

func testParseMLXJSONMissingSegmentsKeyIsNil() {
	let json = "{\"text\": \" hi\", \"language\": \"en\"}"
	check(parseMLXWhisperJSON(Data(json.utf8)) == nil, "missing segments key must yield nil")
}

func testParseMLXJSONMalformedIsNil() {
	check(parseMLXWhisperJSON(Data("not json at all".utf8)) == nil, "malformed JSON must yield nil")
}

func testParseMLXJSONEmptyTextIsNil() {
	let json = "{\"text\": \"   \", \"segments\": [], \"language\": \"en\"}"
	check(parseMLXWhisperJSON(Data(json.utf8)) == nil, "empty text must yield nil")
}

func testParseMLXJSONMissingLanguage() {
	let json = "{\"text\": \" hi\", \"segments\": []}"
	guard let parsed = parseMLXWhisperJSON(Data(json.utf8)) else {
		check(false, "missing language must still parse")
		return
	}
	check(parsed.language == nil, "language must be nil")
}

// MARK: - Engine / language config resolution

func testDefaultEngineIsApple() {
	checkEqual(resolveDefaultEngine(env: [:], configPath: missingConfig()), "apple", "default engine must be apple")
}

func testEngineFromEnv() {
	checkEqual(resolveDefaultEngine(env: ["CALLVAULT_ENGINE": "mlx-whisper"], configPath: missingConfig()), "mlx-whisper", "env engine must resolve")
}

func testDefaultLanguageIsNil() {
	check(resolveDefaultLanguage(env: [:], configPath: missingConfig()) == nil, "default language must be nil")
}

func testLanguageFromEnv() {
	checkEqual(resolveDefaultLanguage(env: ["CALLVAULT_LANG": "ru"], configPath: missingConfig()), "ru", "env language must resolve")
}

func testEngineEnvPrecedesConfigFile() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "CALLVAULT_ENGINE=apple\n".write(toFile: cfg, atomically: true, encoding: .utf8)
	checkEqual(resolveDefaultEngine(env: ["CALLVAULT_ENGINE": "mlx-whisper"], configPath: cfg), "mlx-whisper", "env must override the config file")
}

func testNormalizeEngineName() {
	checkEqual(normalizeEngineName("apple"), "apple", "apple engine must normalize")
	checkEqual(normalizeEngineName("MLX-Whisper"), "mlx-whisper", "engine names must be case-insensitive")
	check(normalizeEngineName("mlx_whisper") == nil, "unknown engine spelling must be rejected")
}

// MARK: - Backup media (.m4a + opt-in paired .MOV) copy

func backupDirForTests() -> (backup: String, audioDir: String) {
	let backup = (root as NSString).appendingPathComponent("backup")
	let audioDir = (backup as NSString).appendingPathComponent("audio")
	try? FileManager.default.createDirectory(atPath: audioDir, withIntermediateDirectories: true)
	return (backup, audioDir)
}

func testBackupCopiesAudioOnlyByDefault() {
	touch("x.m4a", contents: Data("audio-bytes".utf8))
	touch("x.MOV", contents: Data("mov-bytes".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "one paired record expected")
	guard records.count == 1 else { return }
	let (backup, audioDir) = backupDirForTests()
	let result = backupRecordMedia(records: records, backupDir: backup, audioDir: audioDir)
	checkEqual(result.copied, 1, "only audio must be copied by default")
	let files = (try? FileManager.default.contentsOfDirectory(atPath: audioDir)) ?? []
	check(files.contains { $0.hasSuffix(".m4a") }, "backup must contain the .m4a")
	check(!files.contains { $0.hasSuffix(".MOV") }, "paired .MOV must be skipped by default")
}

func testBackupIncludesPairedMovWhenOptedIn() {
	touch("x.m4a", contents: Data("audio-bytes".utf8))
	touch("x.MOV", contents: Data("mov-bytes".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "one paired record expected")
	guard records.count == 1 else { return }
	let (backup, audioDir) = backupDirForTests()
	let result = backupRecordMedia(records: records, backupDir: backup, audioDir: audioDir, includeMov: true)
	checkEqual(result.copied, 2, "audio and paired MOV must both be copied when opted in")
	let files = (try? FileManager.default.contentsOfDirectory(atPath: audioDir)) ?? []
	check(files.contains { $0.hasSuffix(".m4a") }, "backup must contain the .m4a")
	check(files.contains { $0.hasSuffix(".MOV") }, "backup must contain the paired .MOV")
	checkEqual(files.count, 2, "exactly two files must be backed up")
}

func testBackupIdempotentOnSecondRun() {
	touch("x.m4a", contents: Data("audio-bytes".utf8))
	touch("x.MOV", contents: Data("mov-bytes".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	let (backup, audioDir) = backupDirForTests()
	_ = backupRecordMedia(records: records, backupDir: backup, audioDir: audioDir, includeMov: true)
	let second = backupRecordMedia(records: records, backupDir: backup, audioDir: audioDir, includeMov: true)
	checkEqual(second.copied, 0, "re-running backup must copy nothing new")
}

func testBackupLoneMovGetsMovExtension() {
	touch("only.MOV", contents: Data("mov-only-bytes".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	checkEqual(records.count, 1, "one lone-MOV record expected")
	guard records.count == 1 else { return }
	let (backup, audioDir) = backupDirForTests()
	let result = backupRecordMedia(records: records, backupDir: backup, audioDir: audioDir)
	checkEqual(result.copied, 1, "lone MOV must copy exactly once (no self-pair copy)")
	let files = (try? FileManager.default.contentsOfDirectory(atPath: audioDir)) ?? []
	check(files.contains { $0.hasSuffix(".MOV") }, "lone MOV must keep the .MOV extension")
	check(!files.contains { $0.hasSuffix(".m4a") }, "lone MOV must not be renamed to .m4a")
}

func testBackupSkipsWhenBackupDirIsSourceDir() {
	touch("x.m4a", contents: Data("already-there".utf8))
	touch("x.MOV", contents: Data("already-there-mov".utf8))
	let records = fetchFolderRecords(dir: root, transcriptFor: noTranscript)
	// backup-dir == the source dir: nothing may be copied back onto itself
	let audioDir = (root as NSString).appendingPathComponent("audio")
	try? FileManager.default.createDirectory(atPath: audioDir, withIntermediateDirectories: true)
	let result = backupRecordMedia(records: records, backupDir: root, audioDir: audioDir, includeMov: true)
	checkEqual(result.copied, 0, "sources already under the backup dir must not be copied")
}

func testBackupSkipsSymlinkedAndUnstandardizedBackupDir() {
	let backup = (root as NSString).appendingPathComponent("backup")
	let audioDir = (backup as NSString).appendingPathComponent("audio")
	try? FileManager.default.createDirectory(atPath: audioDir, withIntermediateDirectories: true)
	touch("backup/x.m4a", contents: Data("audio".utf8))
	touch("backup/x.MOV", contents: Data("mov".utf8))
	let records = fetchFolderRecords(dir: backup, transcriptFor: noTranscript)
	let alias = (root as NSString).appendingPathComponent("backup-alias")
	try? FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: backup)
	let viaAlias = backupRecordMedia(records: records, backupDir: alias, audioDir: audioDir, includeMov: true)
	checkEqual(viaAlias.copied, 0, "symlinked backup dir must skip sources")
	let sub = (root as NSString).appendingPathComponent("sub")
	try? FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
	let unstandardized = "\(root)/sub/../backup"
	let viaDotDot = backupRecordMedia(records: records, backupDir: unstandardized, audioDir: audioDir, includeMov: true)
	checkEqual(viaDotDot.copied, 0, "unstandardized backup dir must skip sources")
}

func testBackupMovConfigDefaultsFalse() {
	check(!resolveBackupMov(env: [:], configPath: missingConfig()), "backup-mov must default to false")
}

func testBackupMovFromEnvAndConfigFile() {
	check(resolveBackupMov(env: ["CALLVAULT_BACKUP_MOV": "true"], configPath: missingConfig()), "env backup-mov must resolve")
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "CALLVAULT_BACKUP_MOV=true\n".write(toFile: cfg, atomically: true, encoding: .utf8)
	check(resolveBackupMov(env: [:], configPath: cfg), "config file backup-mov must resolve")
}

// MARK: - Runner

let cases: [(String, () -> Void)] = [
	("audio extensions accepted", testAudioExtensionsAccepted),
	("non-audio extensions rejected", testNonAudioExtensionsRejected),
	("mov extensions", testMovExtensions),
	("title strips extension", testTitleStripsExtension),
	("record id stable for same content", testRecordIDStableForSameContent),
	("record id differs for different content", testRecordIDDiffersForDifferentContent),
	("record id independent of filename", testRecordIDIndependentOfFilename),
	("record id non-null for non-empty content", testRecordIDNonNullForNonEmptyContent),
	("pair mov sibling", testPairMovSibling),
	("pair mov case-insensitive", testPairMovCaseInsensitive),
	("pair mov missing", testPairMovMissing),
	("pair mov does not pair different basename", testPairMovDoesNotPairDifferentBasename),
	("empty directory yields no records", testEmptyDirectoryYieldsNoRecords),
	("non-audio files ignored", testNonAudioFilesIgnored),
	("hidden files ignored", testHiddenFilesIgnored),
	("scan finds all audio formats", testScanFindsAllAudioFormats),
	("recursive scan finds nested files", testRecursiveScanFindsNestedFiles),
	("mov paired with audio", testMovPairedWithAudio),
	("mov-only file becomes record", testMovOnlyFileBecomesRecord),
	("unpaired audio and mov become separate records", testUnpairedAudioAndMovBecomeSeparateRecords),
	("duplicate content deduped", testDuplicateContentDeduped),
	("sort newest first", testSortNewestFirst),
	("createdAt from file mtime", testCreatedAtFromFileMtime),
	("duration from wav", testDurationFromWav),
	("transcript lookup used", testTranscriptLookupUsed),
	("fallback to folder when no Notes DB", testFallbackToFolderWhenNoNotesDB),
	("no records when no Notes and no source dir", testNoRecordsWhenNoNotesAndNoSourceDir),
	("source dir from env expands tilde", testSourceDirFromEnvExpandsTilde),
	("source dir from config file", testSourceDirFromConfigFile),
	("source dir nil when unset", testSourceDirNilWhenUnset),
	("source dir env precedes config file", testSourceDirEnvPrecedesConfigFile),
	("load env file parses quotes and comments", testLoadEnvFileParsesQuotesAndComments),
	("source mode parses nil as auto", testSourceModeParsesNilAsAuto),
	("source mode parses notes and folder", testSourceModeParsesNotesAndFolder),
	("source mode case-insensitive", testSourceModeCaseInsensitive),
	("source mode invalid falls back to auto", testSourceModeInvalidFallsBackToAuto),
	("source mode from config file", testSourceModeFromConfigFile),
	("source mode env precedes config file", testSourceModeEnvPrecedesConfigFile),
	("routing auto notes present", testRoutingAutoNotesPresent),
	("routing auto notes absent uses folder", testRoutingAutoNotesAbsentUsesFolder),
	("routing notes mode wins", testRoutingNotesModeWins),
	("routing folder mode wins", testRoutingFolderModeWins),
	("routing folder mode without source dir", testRoutingFolderModeWithoutSourceDir),
	("routing auto neither", testRoutingAutoNeither),
	("whisper lang nil and empty are auto-detect", testWhisperLangNilAndEmptyAreAutoDetect),
	("whisper lang region suffix stripped", testWhisperLangRegionSuffixStripped),
	("whisper lang aliases", testWhisperLangAliases),
	("whisper lang pass-through", testWhisperLangPassThrough),
	("parse mlx json valid", testParseMLXJSONValid),
	("parse mlx json empty segments still returns", testParseMLXJSONEmptySegmentsStillReturns),
	("parse mlx json missing segments key is nil", testParseMLXJSONMissingSegmentsKeyIsNil),
	("parse mlx json malformed is nil", testParseMLXJSONMalformedIsNil),
	("parse mlx json empty text is nil", testParseMLXJSONEmptyTextIsNil),
	("parse mlx json missing language", testParseMLXJSONMissingLanguage),
	("default engine is apple", testDefaultEngineIsApple),
	("engine from env", testEngineFromEnv),
	("default language is nil", testDefaultLanguageIsNil),
	("language from env", testLanguageFromEnv),
	("engine env precedes config file", testEngineEnvPrecedesConfigFile),
	("normalize engine name", testNormalizeEngineName),
	("backup copies audio only by default", testBackupCopiesAudioOnlyByDefault),
	("backup includes paired mov when opted in", testBackupIncludesPairedMovWhenOptedIn),
	("backup idempotent on second run", testBackupIdempotentOnSecondRun),
	("backup lone mov gets mov extension", testBackupLoneMovGetsMovExtension),
	("backup skips when backup dir is source dir", testBackupSkipsWhenBackupDirIsSourceDir),
	("backup skips symlinked and unstandardized backup dir", testBackupSkipsSymlinkedAndUnstandardizedBackupDir),
	("backup mov config defaults false", testBackupMovConfigDefaultsFalse),
	("backup mov from env and config file", testBackupMovFromEnvAndConfigFile),
]

var totalFailures = 0
var passedCases = 0

for (name, body) in cases {
	makeFixture()
	let before = failures.count
	body()
	let added = failures.count - before
	if added == 0 {
		passedCases += 1
		print("PASS  \(name)")
	} else {
		print("FAIL  \(name)")
		for f in failures[before...] {
			print("      \(f)")
		}
		totalFailures += added
	}
	destroyFixture()
	fflush(stdout)
}

print("")
print("\(passedCases)/\(cases.count) cases passed, \(totalFailures) assertion failure(s).")
exit(totalFailures == 0 ? 0 : 1)
