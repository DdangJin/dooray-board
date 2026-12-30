import DoorayBoardCore
import Foundation
import ImageIO

final class MediaPreview: @unchecked Sendable {
    private struct Sticker: Decodable {
        let stickerPackId: Int
        let stickerId: String
    }

    /// The picture in the message's own row of the room's log.
    static func path(in logs: [[String: Any]], for item: DoorayNotification, channelId: String) -> String? {
        guard let kind = item.mediaKind, let seq = item.channelSeq, seq > 0, DeepLinkValidator.isStrictAsciiDigits(channelId),
              let log = logs.first(where: {
                  DoorayChannelLogEntry.matchesChannel(in: $0, expected: channelId) && DoorayChannelLogEntry.positiveSequence(in: $0) == seq
              }) else { return nil }
        // Never follow a prefixUrl or file URL supplied by a message with the session cookie.
        switch kind {
        case .sticker:
            guard case .message(let content, _) = ServerLogContent.resolve(log),
                  ServerLogContent.integer(content["type"]) == ServerLogContent.sticker,
                  let text = content["text"] as? String,
                  let sticker = try? JSONDecoder().decode(Sticker.self, from: Data(text.utf8)),
                  sticker.stickerPackId >= 0, DeepLinkValidator.isStrictAsciiDigits(sticker.stickerId) else { return nil }
            return "/messenger/v1/api/stickers/\(sticker.stickerPackId)/\(sticker.stickerId)?size=large"
        case .photo:
            guard let file = log["file"] as? [String: Any],
                  let mime = file["mimeType"] as? String, mime.lowercased().hasPrefix("image/"),
                  let id = file["id"] as? String, DeepLinkValidator.isStrictAsciiDigits(id) else { return nil }
            return "/messenger/v2/api/channel/\(channelId)/file/\(id)"
        }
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
