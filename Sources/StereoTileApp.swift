import SwiftUI

@main
struct StereoTileApp: App {
    var body: some Scene {
        WindowGroup("StereoTile") {
            WorkspaceView()
                .frame(minWidth: 930, minHeight: 660)
                .preferredColorScheme(.dark)
                .tint(Color(red: 1, green: 0.67, blue: 0.42))
        }
        .defaultSize(width: 1180, height: 780)
        .windowToolbarStyle(.unifiedCompact)
    }
}
