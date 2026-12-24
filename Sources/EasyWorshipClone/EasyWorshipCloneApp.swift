import SwiftUI

// Closing the operator window quits the app. Without this the borderless projector and
// foldback windows stay open, leaving a black screen on the second display.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard let closing = note.object as? NSWindow, closing.title == "EasyPro" else { return }
            let another = NSApp.windows.contains {
                $0 !== closing && $0.title == "EasyPro" && ($0.isVisible || $0.isMiniaturized)
            }
            if !another { NSApp.terminate(nil) }
        }
    }
}

@main
struct EasyWorshipCloneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            MainDashboardView()
                .frame(minWidth: 1024, minHeight: 768)
                .navigationTitle("EasyPro")
        }
        .windowStyle(.titleBar)
    }
}
