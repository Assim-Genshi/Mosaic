// swift-tools-version: 6.4

import PackageDescription

let strictSwift6Settings: [SwiftSetting] = [
	.defaultIsolation(nil),
	.swiftLanguageMode(.v6),
]

let package = Package(
	name: "Mosaic",
	platforms: [
		.macOS(.v27),
	],
	products: [
		.library(name: "Mosaic", targets: ["Mosaic"]),
	],
	dependencies: [
		.package(url: "https://github.com/pointfreeco/sqlite-data", from: "1.0.0"),
		.package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.3.0"),
		.package(url: "https://github.com/pointfreeco/swift-dependencies", from: "1.9.0"),
		.package(url: "https://github.com/pointfreeco/swift-sharing", from: "2.3.0"),
		.package(url: "https://github.com/pointfreeco/swift-identified-collections", from: "1.1.0"),
		.package(url: "https://github.com/pointfreeco/swift-navigation", from: "2.2.0"),
		.package(url: "https://github.com/weichsel/ZIPFoundation", from: "0.9.21"),
		.package(url: "https://github.com/SnapKit/SnapKit", from: "6.0.0"),
		.package(url: "https://github.com/modelcontextprotocol/swift-sdk", from: "0.12.0"),
		.package(url: "https://github.com/mxcl/Version", from: "2.2.0"),
	],
	targets: [
		.target(
			name: "WebKitSPI",
			publicHeadersPath: "include",
			linkerSettings: [
				.linkedFramework("AppKit"),
				.linkedFramework("CFNetwork"),
				.linkedFramework("Security"),
				.linkedFramework("WebKit"),
			]
		),
		.target(
			name: "Mosaic",
			dependencies: [
				"WebKitSPI",
				.product(name: "Dependencies", package: "swift-dependencies"),
				.product(name: "IdentifiedCollections", package: "swift-identified-collections"),
				.product(name: "MCP", package: "swift-sdk"),
				.product(name: "Sharing", package: "swift-sharing"),
				.product(name: "SnapKit", package: "SnapKit"),
				.product(name: "SQLiteData", package: "sqlite-data"),
				.product(name: "SwiftNavigation", package: "swift-navigation"),
				.product(name: "Version", package: "Version"),
				.product(name: "ZIPFoundation", package: "ZIPFoundation"),
			],
			resources: [
				.process("Resources"),
			],
			swiftSettings: strictSwift6Settings
		),
		.testTarget(
			name: "MosaicTests",
			dependencies: [
				"Mosaic",
				.product(name: "CustomDump", package: "swift-custom-dump"),
				.product(name: "DependenciesTestSupport", package: "swift-dependencies"),
			],
			path: "tests/",
			swiftSettings: strictSwift6Settings
		),
	]
)
