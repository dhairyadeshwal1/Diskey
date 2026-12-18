import AppKit
import DiskeyCore
import SwiftUI

@main
struct DiskeyApp: App {
    @StateObject private var session = DiskeySession()
    @NSApplicationDelegateAdaptor(DiskeyAppDelegate.self) private var delegate
    var body: some Scene {
        Window("Diskey", id: "main") {
            WorkspaceView(session: session)
                .onAppear { delegate.session = session }
                .frame(minWidth: 980, minHeight: 660)
        }
        .defaultSize(width: 1120, height: 760)
        .windowToolbarStyle(.unified)

        Settings { InterfaceSettings() }
    }
}

@MainActor
final class DiskeyAppDelegate: NSObject, NSApplicationDelegate {
    weak var session: DiskeySession?
    func applicationWillTerminate(_ notification: Notification) { session?.shutdown() }
}
