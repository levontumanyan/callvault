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

// MARK: - Config file parsing

func testLoadEnvFileParsesQuotesAndComments() {
	let cfg = (root as NSString).appendingPathComponent("config.env")
	try! "# comment\nKEY=\"quoted value\"\nOTHER=plain\n".write(
		toFile: cfg, atomically: true, encoding: .utf8)
	let values = loadEnvFile(at: cfg)
	checkEqual(values["KEY"], "quoted value", "quoted values must be stripped of quotes")
	checkEqual(values["OTHER"], "plain", "plain values must parse")
	check(values["# comment"] == nil, "comments must be skipped")
}

// MARK: - Runner

let cases: [(String, () -> Void)] = [
	("load env file parses quotes and comments", testLoadEnvFileParsesQuotesAndComments),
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
