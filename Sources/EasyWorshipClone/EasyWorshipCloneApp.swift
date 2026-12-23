import SwiftUI

@main
struct EasyWorshipCloneApp: App {
    var body: some Scene {
        WindowGroup {
            MainDashboardView()
                .frame(minWidth: 1024, minHeight: 768)
                .navigationTitle("EasyPro")
        }
        .windowStyle(.titleBar)
    }
}
