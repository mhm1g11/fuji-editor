import SwiftUI

@main
struct FujiEditorApp: App {
    var body: some Scene {
        WindowGroup {
            EditorScreen().preferredColorScheme(.dark)
        }
    }
}
