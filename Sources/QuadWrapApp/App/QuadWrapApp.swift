import SwiftUI

#if os(iOS) && canImport(UIKit)
@main
struct QuadWrapApp: App {
    @State private var useNativeMetalMode = false
    @State private var shareFileURL: URL?

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottomTrailing) {
                if useNativeMetalMode {
                    MainWorkspaceView()
                } else {
                    WebStudioView { url in
                        shareFileURL = url
                    }
                    .ignoresSafeArea()
                }

                // Compact engine switcher pill (Studio WebGL <-> Native Metal)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        useNativeMetalMode.toggle()
                    }
                } label: {
                    Label(
                        useNativeMetalMode ? "Studio" : "Metal",
                        systemImage: useNativeMetalMode ? "sparkles" : "cpu"
                    )
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 0.8))
                }
                .padding(.trailing, 10)
                .padding(.bottom, 54)
            }
            .preferredColorScheme(.dark)
            .sheet(isPresented: Binding(
                get: { shareFileURL != nil },
                set: { if !$0 { shareFileURL = nil } }
            )) {
                if let url = shareFileURL {
                    ActivityShareSheet(activityItems: [url])
                }
            }
        }
    }
}
#endif
