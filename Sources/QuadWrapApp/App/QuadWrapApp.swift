import SwiftUI

#if os(iOS) && canImport(UIKit)
@main
struct QuadWrapApp: App {
    var body: some Scene {
        WindowGroup {
            MainWorkspaceView()
        }
    }
}
#endif
