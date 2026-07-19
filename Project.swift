import ProjectDescription

let project = Project(
  name: "MobileKVDemo",
  organizationName: "muukii",
  packages: [
    .local(path: "."),
  ],
  targets: [
    .target(
      name: "MobileKVDemo",
      destinations: .iOS,
      product: .app,
      bundleId: "app.muukii.mobilekvdemo",
      deploymentTargets: .iOS("17.0"),
      infoPlist: .extendingDefault(with: [
        "CFBundleDisplayName": "MobileKV",
        "ITSAppUsesNonExemptEncryption": false,
        "UILaunchScreen": .dictionary([:]),
      ]),
      buildableFolders: [
        "Demo/Sources",
      ],
      dependencies: [
        .package(product: "KeyValueStore"),
      ],
      settings: .settings(base: [
        "ASSETCATALOG_COMPILER_APPICON_NAME": "",
        "SWIFT_VERSION": "6.0",
      ])
    ),
  ]
)
