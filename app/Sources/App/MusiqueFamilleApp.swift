import SwiftUI

@main
struct MusiqueFamilleApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var session = AppSession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if let client = session.client, let downloads = session.downloads, let imports = session.imports {
                    MainTabView(client: client, downloads: downloads, imports: imports)
                } else {
                    LoginView()
                }
            }
            .environment(session)
            .environment(session.player)
            .tint(Theme.accent)
            .preferredColorScheme(.dark)
            .task { session.player.start() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { session.player.saveNow() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// The system relaunched the app because background downloads finished.
    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        switch identifier {
        case BackgroundDownloader.sessionIdentifier:
            BackgroundDownloader.shared.backgroundCompletion = completionHandler
            BackgroundDownloader.shared.activate()
        case BackgroundUploader.sessionIdentifier:
            // Imports sent to the server while the app was closed.
            BackgroundUploader.shared.backgroundCompletion = completionHandler
            BackgroundUploader.shared.activate()
        default:
            completionHandler()
        }
    }
}

enum Theme {
    static let accent = Color(red: 1.0, green: 0.48, blue: 0.35)
    static let surface = Color(white: 0.13)
}
