// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "KeyValueStore",
  platforms: [
    .iOS(.v17),
    .macOS(.v14),
  ],
  products: [
    .library(name: "KeyValueStore", targets: ["KeyValueStore"]),
    .executable(name: "mobilekv-bench", targets: ["MobileKVBench"]),
    .executable(name: "mobilekv-crash-probe", targets: ["MobileKVCrashProbe"]),
  ],
  targets: [
    .target(
      name: "CMobileKVCRC",
      publicHeadersPath: "include"
    ),
    .target(
      name: "KeyValueStore",
      dependencies: ["CMobileKVCRC"]
    ),
    .executableTarget(
      name: "MobileKVBench",
      dependencies: ["KeyValueStore"]
    ),
    .executableTarget(
      name: "MobileKVCrashProbe",
      dependencies: ["KeyValueStore"]
    ),
    .testTarget(
      name: "MobileKVTests",
      dependencies: ["KeyValueStore"]
    ),
  ]
)
