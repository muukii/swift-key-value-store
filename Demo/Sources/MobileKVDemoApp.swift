import SwiftUI

/// Launches the interactive iOS harness for exercising MobileKV on-device.
@main
@MainActor
struct MobileKVDemoApp: App {
  @State private var model = DemoModel()

  var body: some Scene {
    WindowGroup {
      DemoScreen(model: model)
    }
  }
}
