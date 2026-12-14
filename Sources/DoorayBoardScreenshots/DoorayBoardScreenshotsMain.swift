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
            print("Usage: DoorayBoardScreenshots [--output <directory> | --generate-icon <output.iconset>]")
            return
        }

        if let iconIdx = args.firstIndex(of: "--generate-icon") {
            guard iconIdx + 1 < args.count else {
                fputs("Error: Missing <output.iconset> for --generate-icon\n", stderr)
                exit(2)
            }
            let exitCode = generateIconset(to: args[iconIdx + 1])
            exit(exitCode)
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
            title: "플랫폼개발팀/412: v1.11.0 배포 체크리스트 승인 요청",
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
                NotificationClassifier.makeNotification(
                    recId: 1030,
                    title: "백엔드 아키텍처 논의",
                    subtitle: nil,
                    body: "김개발: Redis 커넥션 풀 상한 64로 조정 반영했습니다.",
                    deliveredDate: now.addingTimeInterval(-1020),
                    isTest: false,
                    channelId: "103",
                    rule: rule
                ),
            ],
            summaryText: "p99 7ms 안정화 확인 및 14:20 캐시 워밍업 배치 예약 공유",
            summaryActionTag: "공유 완료"
        )
        var coalescedMonitorMsg = NotificationClassifier.makeNotification(
            recId: 103,
            title: "주간 기술 공유회",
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
            title: "주간 기술 공유회",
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
            title: "플랫폼개발팀/412: macOS 알림 보드 v1.11.0 QA 체크리스트",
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
                    body: "GitHub Bot: release-v1.11.0 checks passed",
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
            ],
            summaryText: "카나리 20% 에러율 0.00% 확인, 전체 트래픽 전환 승인 대기",
            summaryActionTag: "승인 필요"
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

    private static func generateIconset(to iconsetDir: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)

        let fm = FileManager.default
        try? fm.createDirectory(atPath: iconsetDir, withIntermediateDirectories: true)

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

        for spec in specs {
            guard let pngData = renderIconPNG(pixels: spec.pixels) else {
                fputs("Error: Failed to render \(spec.filename)\n", stderr)
                return 1
            }
            let dest = (iconsetDir as NSString).appendingPathComponent(spec.filename)
            do {
                try pngData.write(to: URL(fileURLWithPath: dest))
            } catch {
                fputs("Error: Failed to write \(dest): \(error)\n", stderr)
                return 1
            }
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
