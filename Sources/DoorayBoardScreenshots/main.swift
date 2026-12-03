import DoorayBoardCore
import DoorayBoardUI
import Foundation

// Stage 2 Screenshot Renderer Skeleton (ADR-0004: separated from test suite; full rendering in Stage 3)

@main
struct DoorayBoardScreenshotsMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("-h") || args.contains("--help") {
            print("Usage: DoorayBoardScreenshots --output <directory>")
            return
        }
        print("DoorayBoardScreenshots \(AppConstants.appVersion) skeleton ready.")
    }
}
