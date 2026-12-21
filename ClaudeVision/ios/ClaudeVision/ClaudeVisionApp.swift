import SwiftUI
import MWDATCore

@main
struct ClaudeVisionApp: App {
    init() {
        do {
            try Wearables.configure()
            print("[App] DAT SDK configured")
        } catch {
            print("[App] DAT SDK configuration failed: \(error)")
        }
    }

    /// Unit tests run inside the app; they get an empty screen so the real app
    /// (server connection, permission prompts, glasses) stays out of their way.
    private let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup {
            if isRunningTests {
                Color.black
            } else {
                mainView
            }
        }
    }

    private var mainView: some View {
        ContentView()
            .preferredColorScheme(.dark)
            .onOpenURL { url in
                // Handle Meta AI callback after registration/permission
                guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
                else {
                    return // Not a DAT SDK callback
                }

                print("[App] Received DAT SDK callback: \(url)")
                Task {
                    do {
                        _ = try await Wearables.shared.handleUrl(url)
                        print("[App] DAT SDK URL handled successfully")
                    } catch {
                        print("[App] DAT SDK URL error: \(error)")
                    }
                }
            }
    }
}
