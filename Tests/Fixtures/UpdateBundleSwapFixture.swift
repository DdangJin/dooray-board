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
            try UpdateBundleSwap.install(at: target) { destination in
                try FileManager.default.copyItem(at: staged, to: destination)
                _exit(75)
            }
        case "after":
            try UpdateBundleSwap.publish(staged, at: target)
            _exit(75)
        case "publish":
            try UpdateBundleSwap.publish(staged, at: target)
        default:
            preconditionFailure("Unknown interruption point")
        }
    }
}
