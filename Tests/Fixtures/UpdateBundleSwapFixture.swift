import Darwin
import Foundation

@main
struct UpdateBundleSwapFixture {
    static func main() throws {
        let parent = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let target = parent.appendingPathComponent("DoorayBoard.app")
        let staged = parent.appendingPathComponent("staged.app")
        switch CommandLine.arguments[2] {
        case "before":
            _ = try UpdateBundleSwap.install(at: target, validateExisting: { _ in }) { destination in
                try FileManager.default.copyItem(at: staged, to: destination)
                _exit(75)
            }
        case "after":
            try UpdateBundleSwap.publish(staged, at: target) { _ in }
            _exit(75)
        case "publish":
            try UpdateBundleSwap.publish(staged, at: target) { _ in }
        default:
            preconditionFailure("Unknown interruption point")
        }
    }
}
