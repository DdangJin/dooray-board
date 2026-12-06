import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation

@main
@MainActor
struct DoorayBoardScreenshotsMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("-h") || args.contains("--help") {
            print("Usage: DoorayBoardScreenshots --output <directory>")
            return
        }

        let outputDir: String
        if let idx = args.firstIndex(of: "--output"), idx + 1 < args.count {
            outputDir = args[idx + 1]
        } else if let first = args.first, !first.hasPrefix("-") {
            outputDir = first
        } else {
            fputs("Error: Missing --output <directory>\n", stderr)
            exit(2)
        }

        let exitCode = renderAll(to: outputDir)
        exit(exitCode)
    }

    private static func renderAll(to outputDir: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)

        let fm = FileManager.default
        try? fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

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
            title: "플랫폼개발팀/412: v1.9.1 배포 체크리스트 승인 요청",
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
            isPinned: true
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
        let multiGroupThread = ChannelCard(
            channelId: "103",
            title: "백엔드 아키텍처 논의",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 105,
                    title: "백엔드 아키텍처 논의",
                    subtitle: nil,
                    body: "정서버: p99 레이턴시 18ms -> 7ms 로 안정화 확인됐습니다.",
                    deliveredDate: now.addingTimeInterval(-420),
                    isTest: false,
                    channelId: "103",
                    rule: rule
                ),
                NotificationClassifier.makeNotification(
                    recId: 104,
                    title: "백엔드 아키텍처 논의",
                    subtitle: nil,
                    body: "최인프라: 캐시 워밍업 배치 14:20에 자동 실행 예약했습니다.",
                    deliveredDate: now.addingTimeInterval(-780),
                    isTest: false,
                    channelId: "103",
                    rule: rule
                ),
            ]
        )
        let multiDecayed = ChannelCard(
            channelId: "104",
            title: "주간 기술 공유회",
            messages: [
                NotificationClassifier.makeNotification(
                    recId: 103,
                    title: "주간 기술 공유회",
                    subtitle: nil,
                    body: "한QA: 내일 오전 스터디 발표 자료 링크 공유드립니다.",
                    deliveredDate: now.addingTimeInterval(-4200),
                    isTest: false,
                    channelId: "104",
                    rule: rule
                ),
            ]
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
        renderBoardPNG(
            size: boardSize,
            snapshot: multiSnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: (outputDir as NSString).appendingPathComponent("board-multi.png")
        )

        let doorayNewsAtt = NotificationAttachment(
            title: "플랫폼개발팀/412: macOS 알림 보드 v1.9.1 QA 체크리스트",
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
                    body: "GitHub Bot: release-v1.9.1 checks passed",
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
        renderBoardPNG(
            size: boardSize,
            snapshot: attachmentsSnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: (outputDir as NSString).appendingPathComponent("board-attachments.png")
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
            ]
        )
        let heroSnapshot = BoardSnapshot(
            cards: [heroCard],
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            highlightedCardId: heroCard.id
        )
        renderBoardPNG(
            size: boardSize,
            snapshot: heroSnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: (outputDir as NSString).appendingPathComponent("board-hero.png")
        )

        let standbySnapshot = BoardSnapshot(
            cards: [],
            watcherStatus: .watching(appId: 59, lastRecId: 114041),
            dailyHandledCount: 14,
            lastHandledAt: now
        )
        renderBoardPNG(
            size: boardSize,
            snapshot: standbySnapshot,
            settings: settings,
            displays: syntheticDisplays,
            now: now,
            calendar: kstCalendar,
            to: (outputDir as NSString).appendingPathComponent("board-standby.png")
        )

        print("Rendered 4 screenshots cleanly to \(outputDir)")
        return 0
    }

    private static func renderBoardPNG(
        size: NSSize,
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        displays: [DisplayDescriptor],
        now: Date,
        calendar: Calendar,
        to outputPath: String
    ) {
        let board = DedicatedBoardPanel(
            frame: NSRect(origin: .zero, size: size),
            settings: settings,
            mentionMatcher: MentionHighlighter(),
            motionInputProvider: { AccessibilityMotionInput() },
            displaysProvider: { displays },
            nowProvider: { now },
            calendar: calendar
        )
        board.update(
            snapshot: snapshot,
            settings: settings,
            highlightedCardId: snapshot.highlightedCardId,
            pulseHighPriority: false
        )
        guard let contentView = board.contentView else {
            board.close()
            return
        }
        contentView.layoutSubtreeIfNeeded()
        let bounds = contentView.bounds
        guard let panelRep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
            board.close()
            return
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
            board.close()
            return
        }
        canvasRep.size = size

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: canvasRep) {
            NSGraphicsContext.current = ctx
            let bgGrad = NSGradient(colors: [
                NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.14, alpha: 1.0),
                NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.22, alpha: 1.0),
                NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.11, alpha: 1.0),
            ])
            bgGrad?.draw(in: NSRect(origin: .zero, size: size), angle: 35)
            panelRep.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()

        if let pngData = canvasRep.representation(using: .png, properties: [:]) {
            try? pngData.write(to: URL(fileURLWithPath: outputPath))
        }
        board.close()
    }
}
