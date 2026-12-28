import DoorayBoardCore
import Foundation
import ImageIO

final class MediaPreview: @unchecked Sendable {
    private struct Sticker: Decodable {
        let stickerPackId: Int
        let stickerId: String
    }

    static func path(in logs: [[String: Any]], for item: DoorayNotification, channelId: String) -> String? {
        guard let kind = item.mediaKind, DeepLinkValidator.isStrictAsciiDigits(channelId) else { return nil }
        var closestSticker: (delta: Double, path: String)?
        var ambiguousSticker = false
        var photoID: String?
        let logID = item.channelLogId.flatMap { $0.isEmpty ? nil : $0 }
        let sequence = item.channelSeq.flatMap { $0 > 0 ? $0 : nil }
        let hasRowIdentity = logID != nil || sequence != nil
        let acceptsPhotoAlias = kind == .photo && hasRowIdentity
        let photoName = item.hasMediaPlaceholder && item.cleanBody.hasPrefix("[사진] ")
            ? item.cleanBody.dropFirst("[사진] ".count) : nil
        let delivered = item.deliveredDate.timeIntervalSince1970 * 1000
        for log in logs {
            guard DoorayChannelLogEntry.matchesChannel(in: log, expected: channelId),
                  let sent = DoorayChannelLogEntry.wireTimestampMilliseconds(log["sentAt"]) else { continue }
            if let logID, log["id"] as? String != logID { continue }
            if let sequence, DoorayChannelLogEntry.positiveSequence(in: log) != sequence { continue }
            let delta = abs(sent - delivered)
            guard delta <= 5000 else { continue }
            if let sender = item.sender, !matchesSender(sender, in: log, acceptsPhotoAlias: acceptsPhotoAlias) { continue }
            // Never follow a prefixUrl or file URL supplied by a message with the session cookie.
            switch kind {
            case .sticker:
                guard delta <= (closestSticker?.delta ?? .infinity),
                      case .message(let content) = ServerLogContent.resolve(log),
                      ServerLogContent.integer(content["type"]) == ServerLogContent.sticker,
                      let text = content["text"] as? String,
                      let sticker = try? JSONDecoder().decode(Sticker.self, from: Data(text.utf8)),
                      sticker.stickerPackId >= 0, DeepLinkValidator.isStrictAsciiDigits(sticker.stickerId) else { continue }
                let path = "/messenger/v1/api/stickers/\(sticker.stickerPackId)/\(sticker.stickerId)?size=large"
                if let closestSticker, closestSticker.delta == delta {
                    ambiguousSticker = ambiguousSticker || closestSticker.path != path
                } else {
                    closestSticker = (delta, path)
                    ambiguousSticker = false
                }
            case .photo:
                guard let file = log["file"] as? [String: Any],
                      let mime = file["mimeType"] as? String, mime.lowercased().hasPrefix("image/"),
                      let id = file["id"] as? String, DeepLinkValidator.isStrictAsciiDigits(id) else { continue }
                if !hasRowIdentity, let photoName {
                    guard let name = DoorayChannelLogEntry.fileName(in: file), name == photoName else { continue }
                }
                // An OS placeholder can stand for either of two nearby photos.
                if let photoID, photoID != id { return nil }
                photoID = id
            }
        }
        if let photoID { return "/messenger/v2/api/channel/\(channelId)/file/\(photoID)" }
        return ambiguousSticker ? nil : closestSticker?.path
    }

    private static func matchesSender(_ name: String, in log: [String: Any], acceptsPhotoAlias: Bool) -> Bool {
        func nonblank(_ value: Any?) -> String? {
            guard let name = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { return nil }
            return name
        }
        if let explicitName = nonblank(log["senderName"]) { return explicitName == name }
        let sender = log["sender"] as? [String: Any]
        if let memberName = nonblank((sender?["member"] as? [String: Any])?["name"]) {
            // A server photo notification can carry customName for this exact row.
            // Do not use that alias to break a sender conflict in a heuristic match.
            return memberName == name || (acceptsPhotoAlias && nonblank(log["customName"]) == name)
        }
        let alternateName = nonblank(log["customName"])
            ?? nonblank((log["bot"] as? [String: Any])?["name"])
            ?? nonblank((sender?["bot"] as? [String: Any])?["name"])
        return alternateName == nil || alternateName == name
    }

    private static let imageLimit = 16 * 1024 * 1024
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pendingCount = 0
    private var pendingBytes = 0

    init(queue: DispatchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.preview", qos: .utility)) {
        self.queue = queue
    }

    func prepare(_ data: Data?, logger: (any LoggerPort)? = nil, completion: @escaping @Sendable (Data?) -> Void) {
        // Reserve before enqueueing: a serial queue alone still retains every downloaded original.
        guard let data, data.count <= Self.imageLimit, lock.withLock({
            guard pendingCount < 8, pendingBytes + data.count <= 2 * Self.imageLimit else { return false }
            pendingCount += 1
            pendingBytes += data.count
            return true
        }) else {
            completion(nil)
            return
        }
        queue.async { [self] in
            let finish = logger?.beginMemoryMeasurement(.imageDecode)
            let preview = autoreleasepool { Self.validatedImage(data) }
            finish?()
            lock.withLock {
                pendingCount -= 1
                pendingBytes -= data.count
            }
            completion(preview)
        }
    }

    static func validatedImage(_ data: Data, maxPixelCount: Int = 50_000_000) -> Data? {
        guard data.count <= imageLimit,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else { return nil }

        func dimensions(_ properties: [CFString: Any]?) -> (Int, Int)? {
            guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties?[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= maxPixelCount / height else { return nil }
            return (width, height)
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let (width, height) = dimensions(properties) else { return nil }

        // Preserve original timing, looping and transparency only after checking every frame.
        if frameCount > 1 {
            for index in 1..<frameCount {
                let frame = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                guard dimensions(frame) != nil else { return nil }
            }
            return data
        }
        let rotated = (5...8).contains(properties?[kCGImagePropertyOrientation] as? Int ?? 1)
        let w = rotated ? height : width
        let h = rotated ? width : height
        // One rendition covers the tallest board card (140 pt at 2x) and banner resizing.
        guard w > 1024 || h > 280 else { return data }
        let scale = min(1024.0 / Double(w), 280.0 / Double(h))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int((Double(max(w, h)) * scale).rounded()),
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return bytes as Data
    }
}
