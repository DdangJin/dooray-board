import Darwin
import Foundation

@main
struct UpdateBundleSwapFixture {
    static func main() throws {
        let parent = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let target = parent.appendingPathComponent("DoorayBoard.app")
        let staged = parent.appendingPathComponent("staged.app")
        let swap = try UpdateBundleSwap(at: target)
        switch CommandLine.arguments[2] {
        case "before":
            _ = try swap.install(validateExisting: { _ in }) { destination in
                try FileManager.default.copyItem(at: staged, to: destination)
                _exit(75)
            }
        case "after":
            try swap.publish(staged) { _ in }
            _exit(75)
        case "publish":
            FileHandle.standardOutput.write(Data("captured\n".utf8))
            do {
                try swap.publish(staged) { _ in }
            } catch let conflict as UpdateBundleSwap.Conflict where conflict.recoveryDirectory == nil {
                _exit(76)
            }
        default:
            preconditionFailure("Unknown interruption point")
        }
    }
}
