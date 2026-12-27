import ObjectiveC

extension AppDelegate {
    fileprivate func installFixtureObservers() {
        installSystemObservers()
    }
}

@main
struct AccessibilityStatusIconFixture {
    @MainActor
    static func main() throws {
        let application = NSApplication.shared
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let log = directory.appendingPathComponent("app.log")
        let defaults = UserDefaults(suiteName: "AccessibilityStatusIcon-\(UUID().uuidString)")!
        defaults.register(defaults: ["displayStyle": "dedicatedBoard"])
        let logger = ConsoleLogger(filePath: log.path)
        let app = AppDelegate(settingsStore: UserDefaultsSettingsStore(defaults: defaults), logger: logger)
        let item = NSStatusBar.system.statusItem(withLength: 0)
        item.isVisible = false
        defer { NSStatusBar.system.removeStatusItem(item) }
        app.statusItem = item
        let button = item.button!

        if CommandLine.arguments.contains("--paused-permission") {
            app.settingsStore.save(SettingsSnapshot(displayMode: .dedicatedBoard, isPaused: true))
            app.engine.updateWatcherStatus(.permissionDenied(rc: 14))
            app.updateStatusIcon()
            let label = button.accessibilityLabel() ?? ""
            guard label.contains("전체 디스크 접근 권한 필요"), label.contains("일시정지됨"), label == button.toolTip else {
                print("Expected VoiceOver and tooltip to report both permission denial and pause; got: \(label)")
                exit(1)
            }
            app.engine.updateWatcherStatus(.watching(appId: 1, lastRecId: 1))
            app.updateStatusIcon()
            guard button.accessibilityLabel() == "DoorayBoard (⏸ 일시정지됨)" else {
                print("Expected only pause to remain after permission recovery")
                exit(1)
            }
            return
        }

        // Stub only the process-local AppKit getter; never change accessibility preferences.
        let getter = class_getInstanceMethod(NSWorkspace.self,
            #selector(getter: NSWorkspace.accessibilityDisplayShouldDifferentiateWithoutColor))!
        let color = imp_implementationWithBlock({ (_: NSWorkspace) -> Bool in false } as @convention(block) (NSWorkspace) -> Bool)
        let shape = imp_implementationWithBlock({ (_: NSWorkspace) -> Bool in true } as @convention(block) (NSWorkspace) -> Bool)
        let original = method_setImplementation(getter, color)
        defer {
            method_setImplementation(getter, original)
            imp_removeBlock(color)
            imp_removeBlock(shape)
        }

        app.engine.updateWatcherStatus(.watching(appId: 1, lastRecId: 1))
        let message = DoorayNotification(recId: 1, title: "Fixture room", subtitle: nil,
            body: "@fixture", cleanBody: "@fixture", priority: .mention, deliveredDate: Date(),
            isTest: true, channelId: "fixture-room")
        app.engine.show(message, bypassFilter: true)
        app.updateStatusIcon()
        let originalImage = button.image!
        precondition(app.lastStatusIconViewState?.symbolName == "bell.badge.fill", "fixture must start with the color-coded mention")

        app.installFixtureObservers()
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification, object: application)) }
        method_setImplementation(getter, shape)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        let observedSymbol = app.lastStatusIconViewState?.symbolName
        let changedImage = button.image != nil && button.image !== originalImage

        logger.flush()
        let events = try String(contentsOf: log, encoding: .utf8)
        precondition(events.contains("accessibilityChanged"), "the production workspace observer must receive the event")
        app.updateStatusIcon()
        let expectedSymbol = "exclamationmark.bubble.fill"
        precondition(app.lastStatusIconViewState?.symbolName == expectedSymbol && button.image !== originalImage,
            "explicit refresh must render the shape-coded mention, proving the synthetic setting reached the presenter")
        if observedSymbol != expectedSymbol || !changedImage {
            print("Accessibility observer expected \(expectedSymbol) with a changed image; got \(observedSymbol ?? "nil"), changed image: \(changedImage)")
            exit(1)
        }
    }
}
