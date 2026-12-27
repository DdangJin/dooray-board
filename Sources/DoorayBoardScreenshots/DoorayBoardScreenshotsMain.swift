import AppKit
import Darwin
import DoorayBoardCore
import DoorayBoardUI
import Foundation

@main
@MainActor
struct DoorayBoardScreenshotsMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["-h"] || args == ["--help"] {
            print("Usage: DoorayBoardScreenshots [--output <directory> | --generate-icon <output.iconset>]")
            return
        }

        guard let path = args.last, !path.isEmpty,
              (args.count == 1 && !path.hasPrefix("-"))
              || (args.count == 2 && ["--output", "--generate-icon"].contains(args[0])
                  && !path.hasPrefix("--") && path != "-h") else {
            fputs("Error: Specify --output <directory> or --generate-icon <output.iconset>\n", stderr)
            exit(2)
        }
        exit(args.first == "--generate-icon" ? generateIconset(to: path) : renderAll(to: path))
    }

    private struct RenderFailure: Error, CustomStringConvertible {
        let path: String
        let reason: String

        var description: String { "\(path): \(reason)" }
    }

    private enum Screenshot: String, CaseIterable {
        case boardMulti = "board-multi.png"
        case boardAttachments = "board-attachments.png"
        case boardHero = "board-hero.png"
        case boardStandby = "board-standby.png"
        case bannerMode = "banner-mode.png"
        case bannerExpanded = "banner-expanded.png"

        func inDirectory(_ directory: URL) -> URL {
            directory.appendingPathComponent(rawValue, isDirectory: false)
        }
    }

    private static func renderAll(to outputDir: String) -> Int32 {
        do {
            try publishPNGs(named: Screenshot.allCases.map(\.rawValue), to: outputDir) { staging in
                NSApplication.shared.setActivationPolicy(.prohibited)
                try renderScreenshots(to: staging)
            }
        } catch {
            fputs("Error: \(error)\n", stderr)
            return 1
        }
        print("Rendered \(Screenshot.allCases.count) screenshots cleanly to \(outputDir)")
        return 0
    }

    private struct PathSnapshot: Equatable {
        let entry: stat

        var type: mode_t { entry.st_mode & S_IFMT }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.type == rhs.type
                && lhs.entry.st_dev == rhs.entry.st_dev
                && lhs.entry.st_ino == rhs.entry.st_ino
                && lhs.entry.st_birthtimespec.tv_sec == rhs.entry.st_birthtimespec.tv_sec
                && lhs.entry.st_birthtimespec.tv_nsec == rhs.entry.st_birthtimespec.tv_nsec
                && lhs.entry.st_mtimespec.tv_sec == rhs.entry.st_mtimespec.tv_sec
                && lhs.entry.st_mtimespec.tv_nsec == rhs.entry.st_mtimespec.tv_nsec
                && lhs.entry.st_size == rhs.entry.st_size
        }
    }

    nonisolated private static func snapshot(at url: URL) throws -> PathSnapshot? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return PathSnapshot(entry: info) }
        let code = errno
        if code == ENOENT { return nil }
        throw filesystemFailure(at: url, action: "could not inspect path", code: code)
    }

    nonisolated private static func filesystemFailure(at url: URL, action: String, code: Int32) -> RenderFailure {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        return RenderFailure(path: url.path, reason: "\(action): \(error.localizedDescription)")
    }

    struct PNGPublication {
        let destination: URL
        private let staged: URL
        private let backup: URL
        private let original: PathSnapshot?
        private var hasBackup = false
        private var published: PathSnapshot?

        init(destination: URL, staged: URL) throws {
            self.destination = destination
            self.staged = staged
            self.backup = staged.deletingLastPathComponent().appendingPathComponent(".previous-\(staged.lastPathComponent)")
            original = try snapshot(at: destination)
            if let original, original.type != S_IFREG {
                throw RenderFailure(path: destination.path, reason: "expected a regular PNG destination, not a link or special file")
            }
        }

        private func move(_ from: URL, to: URL, action: String) throws {
            guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                throw filesystemFailure(at: destination, action: action, code: errno)
            }
        }

        mutating func publish() throws {
            let action = "could not publish PNG"
            guard let rendered = try snapshot(at: staged), rendered.type == S_IFREG else {
                throw RenderFailure(path: destination.path, reason: "\(action): staged file is missing or not a regular PNG")
            }
            if let original {
                let conflict = RenderFailure(path: destination.path, reason: "\(action): destination changed while rendering")
                guard try snapshot(at: destination) == original else { throw conflict }
                // Keep the actual displaced entry. A check before a rename cannot
                // by itself prevent another writer from changing the source name.
                try move(destination, to: backup, action: action)
                hasBackup = true
                guard try snapshot(at: backup) == original else { throw conflict }
            }
            try move(staged, to: destination, action: action)
            published = rendered
        }

        func rollBack() throws {
            let action = "could not roll back PNG"
            if let published, try snapshot(at: destination) == published {
                // Retire into private staging before deleting anything. If the
                // source changed after the check, return the captured occupant.
                try move(destination, to: staged, action: action)
                if try snapshot(at: staged) != published {
                    try move(staged, to: destination, action: action)
                }
            }
            if hasBackup {
                // Never replace a late occupant while restoring the original.
                try move(backup, to: destination, action: action)
            }
        }
    }

    static func publishPNGs(named filenames: [String], to outputDir: String, render: (URL) throws -> Void) throws {
        let directory = URL(fileURLWithPath: outputDir, isDirectory: true).standardizedFileURL
        if try snapshot(at: directory) == nil { try createOutputDirectory(directory.path) }
        guard try snapshot(at: directory)?.type == S_IFDIR else {
            throw RenderFailure(path: directory.path, reason: "could not create directory: expected a real directory")
        }

        // mkdtemp makes a mode-0700 directory on the same filesystem as the final paths.
        var template = directory.appendingPathComponent(".doorayboard-pngs.XXXXXX").path.utf8CString
        let stagedPath = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let stagedPath else {
            throw filesystemFailure(at: directory, action: "could not create private staging directory", code: errno)
        }
        let staging = URL(fileURLWithPath: stagedPath, isDirectory: true)
        var keepStaging = false
        defer {
            if !keepStaging { try? FileManager.default.removeItem(at: staging) }
        }

        var files = try filenames.map {
            try PNGPublication(destination: directory.appendingPathComponent($0), staged: staging.appendingPathComponent($0))
        }
        try render(staging)

        var attempted = 0
        do {
            for index in files.indices {
                attempted += 1
                try files[index].publish()
            }
        } catch {
            var unrestored: [String] = []
            for file in files.prefix(attempted).reversed() {
                do {
                    try file.rollBack()
                } catch {
                    unrestored.append(file.destination.lastPathComponent)
                }
            }
            if !unrestored.isEmpty {
                keepStaging = true
                throw RenderFailure(
                    path: staging.path,
                    reason: "\(error); could not roll back \(unrestored.joined(separator: ", ")); staging retained"
                )
            }
            throw error
        }
    }

    private static func createOutputDirectory(_ path: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw RenderFailure(path: path, reason: "could not create directory: \(error.localizedDescription)")
        }
    }

    private static func writePNG(_ bitmap: NSBitmapImageRep, to path: String) throws {
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw RenderFailure(path: path, reason: "could not encode PNG")
        }
        try writePNG(png, to: path)
    }

    private static func writePNG(_ png: Data, to path: String) throws {
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            throw RenderFailure(path: path, reason: "could not write PNG: \(error.localizedDescription)")
        }
    }

    private static func renderScreenshots(to outputDir: URL) throws {
        var kstCalendar = Calendar(identifier: .gregorian)
        kstCalendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600) ?? .current
        let now = kstCalendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10, minute: 13, second: 0))
            ?? Date(timeIntervalSince1970: 1_796_605_980)
        let boardSize = NSSize(width: 1920, height: 1080)
        let syntheticDisplays = [
            DisplayDescriptor(
                displayId: 1,
                name: "Built-in Retina Display",
                frame: DisplayRect(x: 0, y: 0, width: 1512, height: 982),
                visibleFrame: DisplayRect(x: 0, y: 0, width: 1512, height: 944),
                isPrimary: true
            ),
            DisplayDescriptor(
                displayId: 2,
                name: "Studio Display",
                frame: DisplayRect(x: 1512, y: 0, width: 1920, height: 1080),
                visibleFrame: DisplayRect(x: 1512, y: 0, width: 1920, height: 1055),
                isPrimary: false
            ),
        ]
        let rule = MentionRule(keywords: ["@김개발"], includeChannelMention: false)
        let settings = SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            mentionKeywords: rule.keywords,
            targetDisplayName: "Studio Display",
            targetDisplayId: 2
        )

        let mentionAtt = NotificationAttachment(
            title: "플랫폼개발팀/412: v\(AppConstants.appVersion) 배포 체크리스트 승인 요청",
            text: "@김개발 스테이징 검증 완료되었으니 프로덕션 배포 검토 부탁드립니다.",
            titleLink: "https://example.dooray.com/project/tasks/412",
            colorHex: "#ff9f0a",
            extraCount: 1
        )
        let multiMention = ChannelCard(
            channelId: "101",
            title: "프로덕션 배포 · 릴리즈",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 101,
                    title: "프로덕션 배포 · 릴리즈",
                    subtitle: nil,
                    body: "박리드: @김개발 오늘 15:00 배포 게이트 확인 부탁드립니다.",
                    deliveredDate: now.addingTimeInterval(-95),
                    isTest: false,
                    channelId: "101",
                    attachment: mentionAtt,
                    rule: rule
                ),
            ],
            isPinned: true,
            summaryText: "오늘 15:00 스테이징 검증 후 프로덕션 배포 체크리스트 승인 필요",
            summaryActionTag: "승인 필요",
            isVIP: true
        )
        let multiDM = ChannelCard(
            channelId: "102",
            title: "이디자인",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 102,
                    title: "이디자인",
                    subtitle: nil,
                    body: "신규 대시보드 다크 모드 시안 피그마에 올려뒀어요! 시간 되실 때 확인 부탁드려요.",
                    deliveredDate: now.addingTimeInterval(-240),
                    isTest: false,
                    channelId: "102",
                    rule: rule
                ),
            ]
        )
        let boardThread = ThreadIdentity(channelId: "103", parentRoom: "백엔드 개발팀", topic: "아키텍처 논의")
        let boardThreadTitle = "\(boardThread.parentRoom) | \(boardThread.topic)"
        let multiGroupThread = ChannelCard(
            channelId: boardThread.channelId,
            title: boardThreadTitle,
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 105,
                    title: boardThreadTitle,
                    subtitle: nil,
                    body: "정서버: p99 레이턴시 18ms -> 7ms 로 안정화 확인됐습니다.",
                    deliveredDate: now.addingTimeInterval(-420),
                    isTest: false,
                    channelId: boardThread.channelId,
                    rule: rule,
                    thread: boardThread
                ),
                NotificationClassifier.makeNotification(
                    recId: 104,
                    title: boardThreadTitle,
                    subtitle: nil,
                    body: "최인프라: 캐시 워밍업 배치 14:20에 자동 실행 예약했습니다.",
                    deliveredDate: now.addingTimeInterval(-780),
                    isTest: false,
                    channelId: boardThread.channelId,
                    rule: rule,
                    thread: boardThread
                ),
                NotificationClassifier.makeNotification(
                    recId: 1030,
                    title: boardThreadTitle,
                    subtitle: nil,
                    body: "김개발: Redis 커넥션 풀 상한 64로 조정 반영했습니다.",
                    deliveredDate: now.addingTimeInterval(-1020),
                    isTest: false,
                    channelId: boardThread.channelId,
                    rule: rule,
                    thread: boardThread
                ),
            ],
            summaryText: "p99 7ms 안정화 확인 및 14:20 캐시 워밍업 배치 예약 공유",
            summaryActionTag: "공유 완료"
        )
        var coalescedMonitorMsg = NotificationClassifier.makeNotification(
            recId: 103,
            title: "개발팀 | 운영",
            subtitle: nil,
            body: "한QA: 내일 오전 스터디 발표 자료 링크 공유드립니다.",
            deliveredDate: now.addingTimeInterval(-4200),
            isTest: false,
            channelId: "104",
            rule: rule
        )
        coalescedMonitorMsg.repeatCount = 2
        let multiDecayed = ChannelCard(
            channelId: "104",
            title: "개발팀 | 운영",
            messages: [coalescedMonitorMsg]
        )
        let botNews = ChannelCard(
            channelId: "105",
            title: "Dooray! News",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 106,
                    title: "Dooray! News",
                    subtitle: nil,
                    body: "Dooray! 업무: 2026년 하반기 보안 점검 일정 안내",
                    deliveredDate: now.addingTimeInterval(-300),
                    isTest: false,
                    channelId: "105",
                    rule: rule
                ),
            ]
        )
        let botCI = ChannelCard(
            channelId: "106",
            title: "GitHub Actions",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 107,
                    title: "GitHub Actions",
                    subtitle: nil,
                    body: "GitHub Bot: main #482 build & Swift regression tests passed",
                    deliveredDate: now.addingTimeInterval(-520),
                    isTest: false,
                    channelId: "106",
                    rule: rule
                ),
            ]
        )

        let multiSnapshot = BoardSnapshot(
            cards: [multiMention, multiDM, multiGroupThread, multiDecayed, botNews, botCI],
            snoozedCards: [
                SnoozedCard(
                    card: ChannelCard(channelId: "199", title: "마케팅 협업 채널", messages: []),
                    wakeAt: now.addingTimeInterval(1800)
                ),
            ],
            dismissedHistory: [
                ChannelCard(channelId: "198", title: "점심 메뉴 투표방", messages: []),
            ],
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            highlightedCardId: multiMention.id,
            dailyHandledCount: 14,
            lastHandledAt: now
        )
        try renderBoardPNG(
            size: boardSize,
            snapshot: multiSnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: Screenshot.boardMulti.inDirectory(outputDir).path
        )

        let doorayNewsAtt = NotificationAttachment(
            title: "플랫폼개발팀/412: macOS 알림 보드 v\(AppConstants.appVersion) QA 체크리스트",
            text: "@김개발 첨부 본문 내 멘션 키워드가 감지되어 P1 @멘션 카드로 자동 승격되었습니다. 자동 테스트 및 라이트 모드 가독성 검증을 확인해 주세요.",
            titleLink: "https://example.dooray.com/project/tasks/412",
            colorHex: "#6a7dd0",
            extraCount: 2
        )
        let newsCard = ChannelCard(
            channelId: "201",
            title: "Dooray! News",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 201,
                    title: "Dooray! News",
                    subtitle: "Dooray Messenger",
                    body: "Comment @김개발",
                    deliveredDate: now.addingTimeInterval(-70),
                    isTest: false,
                    channelId: "201",
                    attachment: doorayNewsAtt,
                    rule: rule
                ),
            ]
        )
        let monitorAtt = NotificationAttachment(
            title: "[WARNING] api-gateway-prod CPU 사용률 임계치 초과",
            text: "Cluster: ap-northeast-2-prod · Threshold: 85% (현재 91.4%, 3분 지속)\n상세 대시보드 링크에서 오토스케일링 이벤트를 확인하세요.",
            titleLink: "https://example.dooray.com/monitoring/alerts/884",
            colorHex: "red",
            extraCount: 1
        )
        let monitorCard = ChannelCard(
            channelId: "202",
            title: "Monitoring Alerts",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 202,
                    title: "Monitoring Alerts",
                    subtitle: nil,
                    body: "Grafana Bot: Alert firing",
                    deliveredDate: now.addingTimeInterval(-190),
                    isTest: false,
                    channelId: "202",
                    attachment: monitorAtt,
                    rule: rule
                ),
            ],
            isPinned: true
        )
        let extraTickerBot = ChannelCard(
            channelId: "203",
            title: "GitHub Actions",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 203,
                    title: "GitHub Actions",
                    subtitle: nil,
                    body: "GitHub Bot: release-v\(AppConstants.appVersion) checks passed",
                    deliveredDate: now.addingTimeInterval(-310),
                    isTest: false,
                    channelId: "203",
                    rule: rule
                ),
            ]
        )
        let attachmentsSnapshot = BoardSnapshot(
            cards: [newsCard, monitorCard, extraTickerBot],
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            highlightedCardId: newsCard.id
        )
        try renderBoardPNG(
            size: boardSize,
            snapshot: attachmentsSnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: Screenshot.boardAttachments.inDirectory(outputDir).path
        )

        let heroCard = ChannelCard(
            channelId: "301",
            title: "프로덕션 배포 · 릴리즈",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 302,
                    title: "프로덕션 배포 · 릴리즈",
                    subtitle: nil,
                    body: "박리드: @김개발 카나리 트래픽 20% 에러율 0.00% 확인했습니다. 전체 전환 진행할까요?",
                    deliveredDate: now.addingTimeInterval(-45),
                    isTest: false,
                    channelId: "301",
                    attachment: mentionAtt,
                    rule: rule
                ),
                NotificationClassifier.makeNotification(
                    recId: 301,
                    title: "프로덕션 배포 · 릴리즈",
                    subtitle: nil,
                    body: "이모바일: iOS / macOS 클라이언트 릴리즈 노트 초안 공유 완료했습니다.",
                    deliveredDate: now.addingTimeInterval(-420),
                    isTest: false,
                    channelId: "301",
                    rule: rule
                ),
            ],
            summaryText: "카나리 20% 에러율 0.00% 확인, 전체 트래픽 전환 승인 대기",
            summaryActionTag: "승인 필요"
        )
        let heroSnapshot = BoardSnapshot(
            cards: [heroCard],
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            highlightedCardId: heroCard.id
        )
        try renderBoardPNG(
            size: boardSize,
            snapshot: heroSnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: Screenshot.boardHero.inDirectory(outputDir).path
        )

        let standbySnapshot = BoardSnapshot(
            cards: [],
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            dailyHandledCount: 14,
            lastHandledAt: now
        )
        try renderBoardPNG(
            size: boardSize,
            snapshot: standbySnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: Screenshot.boardStandby.inDirectory(outputDir).path
        )

        let bannerSettings = SettingsSnapshot(
            displayMode: .banner,
            filterMode: .priorityAll,
            mentionKeywords: rule.keywords,
            targetDisplayName: "Built-in Retina Display",
            targetDisplayId: 1,
            toastDuration: 6.0,
            bannerPosition: .topRight
        )
        let bannerThread = ThreadIdentity(channelId: "402", parentRoom: "인프라운영방", topic: "장애 대응 체크리스트")
        let threadNotification = NotificationClassifier.makeNotification(
            recId: 402,
            title: "\(bannerThread.parentRoom) | \(bannerThread.topic)",
            subtitle: nil,
            body: "이데브옵스: 전환 후 오류가 없는 것을 확인했습니다.",
            deliveredDate: now.addingTimeInterval(-48),
            isTest: false,
            channelId: bannerThread.channelId,
            rule: rule,
            thread: bannerThread
        )
        func panel(_ notification: DoorayNotification) -> BannerPanel {
            BannerPanel(
                notification: notification, settings: bannerSettings, mentionMatcher: MentionHighlighter(),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true, reduceTransparency: true) },
                nowProvider: { now }, calendar: kstCalendar
            )
        }
        let messages = [
            "박기획: 오늘 오후 회의 시간을 바꿔야 합니다.",
            "박기획: 오후 3시는 어떠세요?",
            "이개발: 3시부터 가능합니다.",
            "최디자인: 저도 그 시간에 참석할게요.",
            "박기획: 그럼 오후 3시에 만나요.",
            "박기획: 장소는 그대로 2층 회의실입니다.",
        ]
        func meeting(_ index: Int) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: Int64(410 + index), title: "제품 회의", subtitle: nil, body: messages[index],
                deliveredDate: now.addingTimeInterval(Double(index - messages.count) * 20),
                isTest: false, channelId: "410", rule: rule
            )
        }
        let group = panel(meeting(0))
        for index in messages.indices.dropFirst() { group.coalesce(meeting(index)) }
        group.displaySummary(CardSummaryResult(text: "오늘 회의가 오후 3시로 바뀌었습니다. 2층 회의실에서 만납니다.", actionTag: "일정 변경"))

        let mention = NotificationClassifier.makeNotification(
            recId: 401, title: "서비스 배포", subtitle: nil,
            body: "박리드: @김개발 15시 배포 전 점검 부탁해요.",
            deliveredDate: now.addingTimeInterval(-12), isTest: false, channelId: "101",
            attachment: mentionAtt, rule: rule
        )
        let panels = [group, panel(mention), panel(threadNotification)]
        defer { panels.forEach { $0.close() } }
        try renderBannerShowcasePNG(
            size: NSSize(width: 1600, height: 900), banners: panels,
            to: Screenshot.bannerMode.inDirectory(outputDir).path
        )
        group.setExpanded(true, maxHeight: 480)
        let expandedPath = Screenshot.bannerExpanded.inDirectory(outputDir).path
        try writePNG(captureBanner(group, path: expandedPath), to: expandedPath)
    }

    private static func captureBanner(_ panel: BannerPanel, path: String) throws -> NSBitmapImageRep {
        guard let view = panel.contentView else {
            throw RenderFailure(path: path, reason: "banner has no content view")
        }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw RenderFailure(path: path, reason: "could not allocate bitmap for banner")
        }
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private static func renderBannerShowcasePNG(
        size: NSSize,
        banners: [BannerPanel],
        to outputPath: String
    ) throws {
        let width = Int(size.width)
        let height = Int(size.height)
        guard let canvasRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw RenderFailure(path: outputPath, reason: "could not allocate banner canvas")
        }
        canvasRep.size = size

        guard let ctx = NSGraphicsContext(bitmapImageRep: canvasRep) else {
            throw RenderFailure(path: outputPath, reason: "could not create banner graphics context")
        }
        do {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high

            guard let bgGrad = NSGradient(colors: [
                NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.17, alpha: 1.0),
                NSColor(calibratedRed: 0.11, green: 0.15, blue: 0.27, alpha: 1.0),
                NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.15, alpha: 1.0),
            ]) else {
                throw RenderFailure(path: outputPath, reason: "could not create banner background")
            }
            bgGrad.draw(in: NSRect(origin: .zero, size: size), angle: 32)

            // Mock desktop top menu bar (28pt height, AppKit coordinates y = size.height - 28)
            let menuBarH: CGFloat = 28
            let menuBarRect = NSRect(x: 0, y: size.height - menuBarH, width: size.width, height: menuBarH)
            NSColor(calibratedWhite: 0.12, alpha: 0.88).setFill()
            menuBarRect.fill()
            NSColor(calibratedWhite: 1.0, alpha: 0.10).setFill()
            NSRect(x: 0, y: size.height - menuBarH, width: size.width, height: 1).fill()

            let leftMenuAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 0.92),
            ]
            NSString(string: "Xcode    File    Edit    View    Product    Window    Help")
                .draw(at: NSPoint(x: 20, y: size.height - 21), withAttributes: leftMenuAttr)

            let rightMenuAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 0.92),
            ]
            if let bell = NSImage(systemSymbolName: "bell.badge.fill", accessibilityDescription: nil) {
                let bellCfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
                if let tinted = bell.withSymbolConfiguration(bellCfg) {
                    NSColor.systemOrange.set()
                    tinted.draw(in: NSRect(x: size.width - 134, y: size.height - 22, width: 15, height: 15))
                }
            }
            let notificationCount = banners.reduce(0) { $0 + $1.coalescedMessageCount }
            NSString(string: "\(notificationCount)    10:13")
                .draw(at: NSPoint(x: size.width - 114, y: size.height - 21), withAttributes: rightMenuAttr)

            // Subtle mock focused editor window on the left so banners visibly float top-right without stealing focus
            let editorRect = NSRect(x: 56, y: 84, width: 1020, height: 740)
            let editorPath = NSBezierPath(roundedRect: editorRect, xRadius: 14, yRadius: 14)
            NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.16, alpha: 0.92).setFill()
            editorPath.fill()
            NSColor(calibratedWhite: 1.0, alpha: 0.12).setStroke()
            editorPath.lineWidth = 1
            editorPath.stroke()

            let titleBarRect = NSRect(x: editorRect.minX, y: editorRect.maxY - 38, width: editorRect.width, height: 38)
            NSColor(calibratedWhite: 1.0, alpha: 0.04).setFill()
            NSBezierPath(roundedRect: titleBarRect, xRadius: 14, yRadius: 14).fill()
            for (idx, dotColor) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
                dotColor.withAlphaComponent(0.75).setFill()
                let dotRect = NSRect(x: editorRect.minX + 18 + CGFloat(idx) * 20, y: editorRect.maxY - 24, width: 11, height: 11)
                NSBezierPath(ovalIn: dotRect).fill()
            }
            let editorTitleAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 0.85, alpha: 0.72),
            ]
            NSString(string: "BoardEngine.swift — 작업 중인 주 모니터 (포커스 유지)")
                .draw(at: NSPoint(x: editorRect.minX + 86, y: editorRect.maxY - 25), withAttributes: editorTitleAttr)

            let codeAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor(calibratedWhite: 0.86, alpha: 0.56),
            ]
            let codeCommentAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: NSColor.systemTeal.withAlphaComponent(0.65),
            ]
            let lines: [(String, Bool)] = [
                ("// 코딩·문서 작업 중에도 DoorayBoard 배너는 키보드 포커스를 뺏지 않습니다.", true),
                ("func processIncomingBatch(_ notifications: [DoorayNotification]) -> [BoardEffect] {", false),
                ("    let visible = engine.showBatch(notifications, bypassFilter: false)", false),
                ("    // 좌우로 쓸어 하나만 닫기 · 제목 줄을 위로 쓸어 모두 가리기", true),
                ("    return visible", false),
                ("}", false),
            ]
            for (idx, item) in lines.enumerated() {
                let y = editorRect.maxY - 88 - CGFloat(idx) * 28
                NSString(string: item.0).draw(
                    at: NSPoint(x: editorRect.minX + 36, y: y),
                    withAttributes: item.1 ? codeCommentAttr : codeAttr
                )
            }

            var cursorTopY = size.height - menuBarH - 18
            for (index, panel) in banners.enumerated() {
                let panelRep = try captureBanner(panel, path: outputPath)
                let destRect = NSRect(
                    x: size.width - panelRep.size.width - 20,
                    y: cursorTopY - panelRep.size.height,
                    width: panelRep.size.width,
                    height: panelRep.size.height
                )
                guard destRect.minY >= 0 else {
                    throw RenderFailure(path: outputPath, reason: "banner \(index + 1) does not fit on the canvas")
                }
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
                shadow.shadowBlurRadius = 18
                shadow.shadowOffset = NSSize(width: 0, height: -6)
                shadow.set()
                guard panelRep.draw(
                    in: destRect,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0,
                    respectFlipped: false,
                    hints: nil
                ) else {
                    throw RenderFailure(path: outputPath, reason: "could not draw banner \(index + 1)")
                }
                cursorTopY = destRect.minY - 12
            }
        }
        try writePNG(canvasRep, to: outputPath)
    }

    private static func renderBoardPNG(
        size: NSSize,
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        displays: [DisplayDescriptor],
        now: Date,
        calendar: Calendar,
        to outputPath: String
    ) throws {
        let board = DedicatedBoardPanel(
            frame: NSRect(origin: .zero, size: size),
            settings: settings,
            mentionMatcher: MentionHighlighter(),
            motionInputProvider: { AccessibilityMotionInput() },
            displaysProvider: { displays },
            nowProvider: { now },
            calendar: calendar
        )
        defer { board.close() }
        board.update(
            snapshot: snapshot,
            settings: settings,
            highlightedCardId: snapshot.highlightedCardId,
            pulseHighPriority: false
        )
        guard let contentView = board.contentView else {
            throw RenderFailure(path: outputPath, reason: "board has no content view")
        }
        contentView.layoutSubtreeIfNeeded()
        let bounds = contentView.bounds
        guard let panelRep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw RenderFailure(path: outputPath, reason: "could not allocate board bitmap")
        }
        panelRep.size = bounds.size
        contentView.cacheDisplay(in: bounds, to: panelRep)

        let width = Int(size.width)
        let height = Int(size.height)
        guard let canvasRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw RenderFailure(path: outputPath, reason: "could not allocate board canvas")
        }
        canvasRep.size = size

        guard let ctx = NSGraphicsContext(bitmapImageRep: canvasRep) else {
            throw RenderFailure(path: outputPath, reason: "could not create board graphics context")
        }
        do {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = ctx
            guard let bgGrad = NSGradient(colors: [
                NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.14, alpha: 1.0),
                NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.22, alpha: 1.0),
                NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.11, alpha: 1.0),
            ]) else {
                throw RenderFailure(path: outputPath, reason: "could not create board background")
            }
            bgGrad.draw(in: NSRect(origin: .zero, size: size), angle: 35)
            guard panelRep.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil) else {
                throw RenderFailure(path: outputPath, reason: "could not draw board")
            }
        }
        try writePNG(canvasRep, to: outputPath)
    }

    private static func generateIconset(to iconsetDir: String) -> Int32 {
        let specs: [(filename: String, pixels: Int)] = [
            ("icon_16x16.png", 16),
            ("icon_16x16@2x.png", 32),
            ("icon_32x32.png", 32),
            ("icon_32x32@2x.png", 64),
            ("icon_128x128.png", 128),
            ("icon_128x128@2x.png", 256),
            ("icon_256x256.png", 256),
            ("icon_256x256@2x.png", 512),
            ("icon_512x512.png", 512),
            ("icon_512x512@2x.png", 1024),
        ]

        do {
            try publishPNGs(named: specs.map(\.filename), to: iconsetDir) { staging in
                NSApplication.shared.setActivationPolicy(.prohibited)
                for spec in specs {
                    guard let pngData = renderIconPNG(pixels: spec.pixels) else {
                        throw RenderFailure(path: spec.filename, reason: "could not render PNG")
                    }
                    let path = staging.appendingPathComponent(spec.filename, isDirectory: false).path
                    try writePNG(pngData, to: path)
                }
            }
        } catch {
            fputs("Error: \(error)\n", stderr)
            return 1
        }
        return 0
    }

    private static func renderIconPNG(pixels: Int) -> Data? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        let side = CGFloat(pixels)
        rep.size = NSSize(width: side, height: side)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        let margin = side * 0.085
        let cardRect = NSRect(x: margin, y: margin, width: side - margin * 2, height: side - margin * 2)
        let corner = cardRect.width * 0.225
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: corner, yRadius: corner)

        let bgGrad = NSGradient(colors: [
            NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.28, alpha: 1.0),
            NSColor(calibratedRed: 0.13, green: 0.22, blue: 0.44, alpha: 1.0),
            NSColor(calibratedRed: 0.17, green: 0.32, blue: 0.58, alpha: 1.0),
        ])
        bgGrad?.draw(in: cardPath, angle: 65)

        // Subtle glass top sheen & crisp border
        NSGraphicsContext.saveGraphicsState()
        cardPath.addClip()
        let sheenRect = NSRect(x: cardRect.minX, y: cardRect.midY, width: cardRect.width, height: cardRect.height * 0.55)
        let sheenGrad = NSGradient(colors: [
            NSColor.white.withAlphaComponent(0.0),
            NSColor.white.withAlphaComponent(0.18),
        ])
        sheenGrad?.draw(in: sheenRect, angle: 90)
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.24).setStroke()
        cardPath.lineWidth = max(1.0, side * 0.014)
        cardPath.stroke()

        // Palette SF Symbol bell.badge.fill (orange P1 badge + white bell)
        let symbolPointSize = max(9.0, side * 0.44)
        let baseConfig = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold)
        let paletteConfig = NSImage.SymbolConfiguration(paletteColors: [
            NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.08, alpha: 1.0),
            NSColor.white,
        ])
        if let rawSym = NSImage(systemSymbolName: "bell.badge.fill", accessibilityDescription: nil),
           let sym = rawSym.withSymbolConfiguration(baseConfig.applying(paletteConfig)) {
            let symSize = sym.size
            let targetRect = NSRect(
                x: (side - symSize.width) / 2.0,
                y: (side - symSize.height) / 2.0,
                width: symSize.width,
                height: symSize.height
            )
            sym.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        return rep.representation(using: .png, properties: [:])
    }
}
