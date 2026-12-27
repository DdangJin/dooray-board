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
        case "recovery":
            let replacement = parent.appendingPathComponent("replacement.app")
            var exchanged = false
            do {
                try swap.publish(staged, rename: { from, to, flags in
                    if !exchanged {
                        try rename(target, replacement, UInt32(RENAME_SWAP))
                    }
                    try rename(from, to, flags)
                    // Exit after the first recovery mutation, or after the
                    // conflict if there was no recovery mutation.
                    if exchanged { _exit(75) }
                    exchanged = true
                }) { _ in }
            } catch let conflict as UpdateBundleSwap.Conflict where conflict.recoveryDirectory == parent {
                _exit(75)
            }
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

    private static func rename(_ source: URL, _ destination: URL, _ flags: UInt32) throws {
        guard renamex_np(source.path, destination.path, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
