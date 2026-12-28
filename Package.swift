// swift-tools-version: 5.9
import PackageDescription

let package = Package(
	name: "callvault",
	platforms: [
		.macOS(.v14)
	],
	products: [
		.executable(name: "callvault", targets: ["callvault"])
	],
	targets: [
		.target(
			name: "CallVaultCore",
			path: "Sources/CallVaultCore"
		),
		.executableTarget(
			name: "callvault",
			dependencies: ["CallVaultCore"],
			path: "Sources/callvault"
		),
		.executableTarget(
			name: "callvault-tests",
			dependencies: ["CallVaultCore"],
			path: "Tests/callvault-tests"
		)
	]
)
