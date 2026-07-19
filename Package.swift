// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "MobileKV",
  platforms: [
    .iOS(.v17),
    .macOS(.v14),
  ],
  products: [
    .library(name: "MobileKV", targets: ["MobileKV"]),
    .executable(name: "mobilekv-bench", targets: ["MobileKVBench"]),
    .executable(name: "mobilekv-crash-probe", targets: ["MobileKVCrashProbe"]),
  ],
  targets: [
    .target(
      name: "CMobileKVCRC",
      publicHeadersPath: "include"
    ),
    .target(
      name: "MobileKV",
      dependencies: ["CMobileKVCRC"]
    ),
    .executableTarget(
      name: "MobileKVBench",
      dependencies: ["MobileKV"]
    ),
    .executableTarget(
      name: "MobileKVCrashProbe",
      dependencies: ["MobileKV"]
    ),
    .testTarget(
      name: "MobileKVTests",
      dependencies: ["MobileKV"]
    ),
  ]
)
