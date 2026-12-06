// swift-tools-version: 5.9
import PackageDescription

let package = Package(
	name: "call-recordings",
	platforms: [
		.macOS(.v14)
	],
	products: [
		.executable(name: "call-recordings", targets: ["call-recordings"])
	],
	targets: [
		.executableTarget(
			name: "call-recordings",
			path: "Sources/call-recordings"
		)
	]
)
