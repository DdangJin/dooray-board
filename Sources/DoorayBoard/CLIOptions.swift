import DoorayBoardCore
import Foundation

public enum CLIPrivacyAction: String, Equatable, Sendable {
    case on
    case off
    case toggle
}

public struct CLIOptions: Equatable, Sendable {
    public var showHelp = false
    public var showVersion = false
    public var showStatus = false
    public var jsonOutput = false
    public var dryRun = false
    public var sendTest = false
    public var clear = false
    public var pause = false
    public var resume = false
    public var hide = false
    public var show = false
    public var privacyAction: CLIPrivacyAction?
    public var title: String?
    public var subtitle: String?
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

    var hasRemoteAction: Bool {
        pause || resume || hide || show || privacyAction != nil || clear
            || simulateReadAll || simulateReadChannel != nil || sendTest
    }

    var dryRunSimulateReadScope: String {
        if simulateReadAll { return "all" }
        guard let channel = simulateReadChannel else { return "none" }
        let scalars = channel.unicodeScalars
        guard channel == "all" || channel == "none" || scalars.contains(where: {
            $0 == "\"" || $0.properties.isWhitespace
                || $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }) else { return channel }

        var literal = "channel:\""
        for scalar in scalars {
            literal += scalar.escaped(asASCII: true)
        }
        return literal + "\""
    }

    public init() {}
}

public enum CLIParseError: Error, Equatable, Sendable {
    case missingValue(flag: String)
    case invalidValue(flag: String, value: String)
    case invalidCombination(message: String)
    case unknownOption(flag: String)

    public var message: String {
        switch self {
        case .missingValue(let flag):
            return "Error: Missing value for \(flag)"
        case .invalidValue(let flag, let value):
            return "Error: Invalid value '\(value)' for \(flag)"
        case .invalidCombination(let message):
            return "Error: \(message)"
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
        --subtitle <text>          Notification subtitle
        --body <text>              Notification body (use --body=<text> for option-looking text)
        --channel-id <id>          Channel ID for grouping / deep link
        --attachment-title <text>  Attachment card title
        --attachment-text <text>   Attachment card body preview
        --attachment-color <hex>   Attachment accent color (e.g. #6a7dd0)
        --attachment-link <url>    Attachment clickable URL (http/https)
                                   Attachment color/link require a nonblank attachment title or text
      --clear                      Clear all active cards and banners, including pinned cards
                                   Keeps snoozed cards and arrivals buffered while paused
      --pause                      Pause incoming notifications on the running instance
      --resume                     Resume incoming notifications on the running instance
      --hide                       Hide the dedicated board panel on the running instance
      --show                       Show the dedicated board panel on the running instance
      --privacy [on|off|toggle]    Set or toggle privacy mode on the running instance
      --simulate-read-channel <id> Simulate reading a channel (auto-dismiss test)
      --simulate-read-all          Simulate marking all channels read
      --probe-enrich <channelId>   Probe latest attachment block via Dooray WAPI
      --status [--json]            Print diagnostic summary and exit
                                   Display names may appear. Host-like display names are hidden.
                                   Does not print message contents, credentials, or internal domains.
      --dry-run                    Validate/print remote IPC actions without sending them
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
            let value = arguments[i + 1]
            guard !value.hasPrefix("--"), value != "-h", value != "-v" else {
                return .failure(.missingValue(flag: flag))
            }
            i += 1
            return .success(value)
        }

        func requireChannelID(for flag: String) -> Result<String, CLIParseError> {
            requireValue(for: flag).flatMap { value in
                let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return id.isEmpty ? .failure(.invalidValue(flag: flag, value: value)) : .success(id)
            }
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
            case "--json":
                opts.jsonOutput = true
            case "--dry-run":
                opts.dryRun = true
            case "--send-test":
                opts.sendTest = true
            case "--clear":
                opts.clear = true
            case "--pause":
                opts.pause = true
            case "--resume":
                opts.resume = true
            case "--hide":
                opts.hide = true
            case "--show":
                opts.show = true
            case "--privacy":
                if i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") {
                    i += 1
                    let raw = arguments[i].lowercased()
                    guard let action = CLIPrivacyAction(rawValue: raw) else {
                        return .failure(.invalidValue(flag: "--privacy", value: arguments[i]))
                    }
                    opts.privacyAction = action
                } else {
                    opts.privacyAction = .toggle
                }
            case "--title":
                switch requireValue(for: arg) {
                case .success(let value): opts.title = value
                case .failure(let err): return .failure(err)
                }
            case "--subtitle":
                switch requireValue(for: arg) {
                case .success(let value): opts.subtitle = value
                case .failure(let err): return .failure(err)
                }
            case "--body":
                switch requireValue(for: arg) {
                case .success(let value): opts.body = value
                case .failure(let err): return .failure(err)
                }
            case let x where x.hasPrefix("--body="):
                opts.body = String(x.dropFirst("--body=".count))
            case "--channel-id":
                switch requireChannelID(for: arg) {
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
                case .success(let value):
                    let link = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard NotificationAttachment(title: nil, text: nil, titleLink: link, colorHex: nil).validLinkURL != nil else {
                        return .failure(.invalidCombination(message: "--attachment-link requires an HTTP or HTTPS URL with a host."))
                    }
                    opts.attachmentLink = link
                case .failure(let err): return .failure(err)
                }
            case "--display":
                switch requireValue(for: arg) {
                case .success(let value):
                    let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else {
                        return .failure(.invalidValue(flag: arg, value: value))
                    }
                    opts.display = name
                case .failure(let err): return .failure(err)
                }
            case "--simulate-read-channel":
                switch requireChannelID(for: arg) {
                case .success(let value): opts.simulateReadChannel = value
                case .failure(let err): return .failure(err)
                }
            case "--simulate-read-all":
                opts.simulateReadAll = true
            case "--probe-enrich":
                switch requireChannelID(for: arg) {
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
        if opts.pause && opts.resume {
            return .failure(.invalidCombination(message: "--pause and --resume cannot be used together."))
        }
        if opts.hide && opts.show {
            return .failure(.invalidCombination(message: "--hide and --show cannot be used together."))
        }
        if opts.jsonOutput && !opts.showStatus {
            return .failure(.invalidCombination(message: "--json can only be used with --status."))
        }
        let hasTestPayloadFlag = opts.title != nil
            || opts.subtitle != nil
            || opts.body != nil
            || opts.channelId != nil
            || opts.attachmentTitle != nil
            || opts.attachmentText != nil
            || opts.attachmentColor != nil
            || opts.attachmentLink != nil
        if hasTestPayloadFlag && !opts.sendTest {
            return .failure(.invalidCombination(message: "--title/--subtitle/--body/--channel-id/--attachment-* require --send-test."))
        }
        if opts.attachmentColor != nil || opts.attachmentLink != nil {
            let hasTitle = opts.attachmentTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let hasText = opts.attachmentText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if !hasTitle && !hasText {
                return .failure(.invalidCombination(
                    message: "--attachment-color and --attachment-link require a nonblank --attachment-title or --attachment-text."
                ))
            }
        }
        if opts.simulateReadAll && opts.simulateReadChannel != nil {
            return .failure(.invalidCombination(message: "--simulate-read-all and --simulate-read-channel cannot be used together."))
        }
        let modeCount = (opts.showStatus ? 1 : 0)
            + (opts.probeEnrichChannel != nil ? 1 : 0)
            + (opts.display != nil ? 1 : 0)
            + (opts.hasRemoteAction || opts.dryRun ? 1 : 0)
        if modeCount > 1 {
            return .failure(.invalidCombination(message: "--status, --probe-enrich, --display and remote actions are mutually exclusive."))
        }
        return .success(opts)
    }
}
