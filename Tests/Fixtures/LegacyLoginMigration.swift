import Foundation

@main
struct LegacyLoginMigrationFixture {
    static func main() {
        let plist = "/Users/example/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist"
        let instructions = AppDelegate.legacyLaunchAgentMigrationInstructions(plistPath: plist)
        let service = "gui/$(id -u)/io.github.ddangjin.dooray-board"
        let steps = instructions.components(separatedBy: "launchctl bootout \(service)")
        let preflight = steps[0]
        precondition(steps.count == 2 && preflight.contains("launchctl print \(service)"),
                     "Migration must show a read-only job lookup before the bootout command")
        precondition(preflight.contains(plist) &&
                     preflight.contains("DoorayBoard.app/Contents/MacOS/DoorayBoard") &&
                     preflight.contains("path") &&
                     preflight.contains("program(없으면 arguments의 첫 항목)") &&
                     preflight.contains("설정 파일의 Program(없으면 ProgramArguments의 첫 항목)"),
                     "A matching label or on-disk plist alone must not authorize removal of the loaded job")
        precondition(preflight.contains("다르거나 확인할 수 없으면 등록을 해제하지 마세요"),
                     "A mismatched or unverifiable loaded job must be left alone")
        precondition(preflight.contains("sudo 없이") &&
                     preflight.contains("launchctl print gui/$(id -u)") &&
                     instructions.contains("미등록") && instructions.contains("LaunchAgents 폴더 밖"),
                     "Migration without a registered agent still requires confirming the GUI domain and can proceed without sudo")
    }
}
