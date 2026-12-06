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
		.executableTarget(
			name: "callvault",
			path: "Sources/callvault"
		)
	]
)
