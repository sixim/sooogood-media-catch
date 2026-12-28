import SwiftUI

@main
struct MediaFetchApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 960, minHeight: 680)
                // magnet: / sooogood:// links go to the open window instead of
                // opening another one with its own copy of every service.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 780)
    }
}
