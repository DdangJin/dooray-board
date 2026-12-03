import AppKit
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// Stage 2 SwiftPM Entrypoint Skeleton (Full CLI, single-instance lock & AppDelegate wiring in Stage 3 Wave 2)

private func printUsage() {
    print("""
    DoorayBoard \(AppConstants.appVersion) (SwiftPM Stage 2 Skeleton)

    Usage:
      DoorayBoard [--status | -v | --version | -h | --help]
    """)
}

private func statusLabel(for result: ReadOnlySQLiteProbe.OpenProbeResult) -> String {
    switch result {
    case .ok:
        return "ok"
    case .permissionDenied(let rc):
        return "permissionDenied(rc=\(rc))"
    case .error(let rc):
        return "error(rc=\(rc))"
    }
}

@main
@MainActor
struct DoorayBoardMain {
    private static var signalSources: [DispatchSourceSignal] = []

    static func main() {
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }

        if args.contains("-h") || args.contains("--help") {
            printUsage()
            return
        }
        if args.contains("-v") || args.contains("--version") {
            print("DoorayBoard \(AppConstants.appVersion)")
            return
        }
        if args.contains("--status") {
            let store = UserDefaultsSettingsStore()
            let settings = store.load()
            let displays = ScreenBridge.descriptors()
            let targetName = settings.targetDisplayName ?? ScreenMatcher.defaultDisplayName(from: displays)
            let resolved = ScreenMatcher.resolveTargetDisplay(
                named: targetName,
                preferredDisplayId: settings.effectiveTargetDisplayId,
                in: displays
            )

            let home = NSHomeDirectory()
            let userNotedPath = (home as NSString).appendingPathComponent(AppConstants.userNotedDBRelativePath)
            let assertionsPath = (home as NSString).appendingPathComponent(AppConstants.dndAssertionsRelativePath)
            let userNotedStatus = ReadOnlySQLiteProbe.canOpenReadOnly(at: userNotedPath)
            let assertionsReadable = FileManager.default.isReadableFile(atPath: assertionsPath)

            print("DoorayBoard \(AppConstants.appVersion) (SwiftPM skeleton)")
            print("displayStyle: \(settings.displayMode.rawValue)")
            print("targetDisplay: \(targetName) -> \(resolved?.name ?? "disconnected")")
            print("usernotedReadOnly: \(statusLabel(for: userNotedStatus))")
            print("focusAssertionsReadable: \(assertionsReadable)")
            return
        }

        // Safe isolated idle loop for Stage 2 PoC RSS/CPU verification (does not acquire production lock).
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }

        app.run()
    }
}
