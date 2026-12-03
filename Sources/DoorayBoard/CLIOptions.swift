import DoorayBoardCore
import Foundation

public struct CLIOptions: Equatable, Sendable {
    public var showHelp = false
    public var showVersion = false
    public var showStatus = false
    public var sendTest = false
    public var clear = false
    public var title: String?
    public var body: String?
    public var channelId: String?
    public var attachmentTitle: String?
    public var attachmentText: String?
    public var attachmentColor: String?
    public var attachmentLink: String?
    public var display: String?
    public var simulateReadChannel: String?
    public var simulateReadAll = false
    public var probeEnrichChannel: String?

    public init() {}
}

public enum CLIParseError: Error, Equatable, Sendable {
    case missingValue(flag: String)
    case unknownOption(flag: String)

    public var message: String {
        switch self {
        case .missingValue(let flag):
            return "Error: Missing value for \(flag)"
        case .unknownOption(let flag):
            return "Error: Unknown option '\(flag)'. Run with --help for usage."
        }
    }
}

public enum CLIParser {
    public static let usageText: String = """
    DoorayBoard \(AppConstants.appVersion) — Dedicated macOS notification board for Dooray Messenger

    Usage:
      DoorayBoard [options]

    Options:
      --display <name>             Temporarily target a display by name or substring
      --send-test                  Send a test notification to the running instance
        --title <text>             Notification title
        --body <text>              Notification body
        --channel-id <id>          Channel ID for grouping / deep link
        --attachment-title <text>  Attachment card title
        --attachment-text <text>   Attachment card body preview
        --attachment-color <hex>   Attachment accent color (e.g. #6a7dd0)
        --attachment-link <url>    Attachment clickable URL (http/https)
      --clear                      Clear all cards from the board
      --simulate-read-channel <id> Simulate reading a channel (auto-dismiss test)
      --simulate-read-all          Simulate marking all channels read
      --probe-enrich <channelId>   Probe latest attachment block via Dooray WAPI
      --status                     Print diagnostic summary (no PII/cookies) and exit
      -v, --version                Print version and exit
      -h, --help                   Show this help message and exit
    """

    public static func parse(_ arguments: [String]) -> Result<CLIOptions, CLIParseError> {
        var opts = CLIOptions()
        var i = 1

        func requireValue(for flag: String) -> Result<String, CLIParseError> {
            guard i + 1 < arguments.count else {
                return .failure(.missingValue(flag: flag))
            }
            i += 1
            return .success(arguments[i])
        }

        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "-h", "--help":
                opts.showHelp = true
            case "-v", "--version":
                opts.showVersion = true
            case "--status":
                opts.showStatus = true
            case "--send-test":
                opts.sendTest = true
            case "--clear":
                opts.clear = true
            case "--title":
                switch requireValue(for: arg) {
                case .success(let value): opts.title = value
                case .failure(let err): return .failure(err)
                }
            case "--body":
                switch requireValue(for: arg) {
                case .success(let value): opts.body = value
                case .failure(let err): return .failure(err)
                }
            case "--channel-id":
                switch requireValue(for: arg) {
                case .success(let value): opts.channelId = value
                case .failure(let err): return .failure(err)
                }
            case "--attachment-title":
                switch requireValue(for: arg) {
                case .success(let value): opts.attachmentTitle = value
                case .failure(let err): return .failure(err)
                }
            case "--attachment-text":
                switch requireValue(for: arg) {
                case .success(let value): opts.attachmentText = value
                case .failure(let err): return .failure(err)
                }
            case "--attachment-color":
                switch requireValue(for: arg) {
                case .success(let value): opts.attachmentColor = value
                case .failure(let err): return .failure(err)
                }
            case "--attachment-link":
                switch requireValue(for: arg) {
                case .success(let value): opts.attachmentLink = value
                case .failure(let err): return .failure(err)
                }
            case "--display":
                switch requireValue(for: arg) {
                case .success(let value): opts.display = value
                case .failure(let err): return .failure(err)
                }
            case "--simulate-read-channel":
                switch requireValue(for: arg) {
                case .success(let value): opts.simulateReadChannel = value
                case .failure(let err): return .failure(err)
                }
            case "--simulate-read-all":
                opts.simulateReadAll = true
            case "--probe-enrich":
                switch requireValue(for: arg) {
                case .success(let value): opts.probeEnrichChannel = value
                case .failure(let err): return .failure(err)
                }
            case let x where x.hasPrefix("-psn_"):
                break
            default:
                return .failure(.unknownOption(flag: arg))
            }
            i += 1
        }
        return .success(opts)
    }
}
