import DoorayBoardCore
import Foundation
import ImageIO

enum MediaPreview {
    private struct Sticker: Decodable {
        let stickerPackId: Int
        let stickerId: String
    }

    static func path(in logs: [[String: Any]], for item: DoorayNotification, channelId: String) -> String? {
        guard let kind = item.mediaKind, DeepLinkValidator.isStrictAsciiDigits(channelId) else { return nil }
        var closest: (delta: Double, path: String)?
        let delivered = item.deliveredDate.timeIntervalSince1970 * 1000
        for log in logs {
            guard let sent = log["sentAt"] as? NSNumber,
                  (log["channelId"] as? String ?? channelId) == channelId else { continue }
            let delta = abs(sent.doubleValue - delivered)
            guard delta <= 5000, delta < (closest?.delta ?? .infinity) else { continue }
            let member = (log["sender"] as? [String: Any])?["member"] as? [String: Any]
            if let sender = item.sender, let name = log["senderName"] as? String ?? member?["name"] as? String,
               !name.isEmpty, name != sender { continue }
            // Never follow a prefixUrl or file URL supplied by a message with the session cookie.
            switch kind {
            case .sticker:
                guard log["type"] as? Int == 5, let text = log["text"] as? String,
                      let sticker = try? JSONDecoder().decode(Sticker.self, from: Data(text.utf8)),
                      sticker.stickerPackId >= 0, DeepLinkValidator.isStrictAsciiDigits(sticker.stickerId) else { continue }
                closest = (delta, "/messenger/v1/api/stickers/\(sticker.stickerPackId)/\(sticker.stickerId)?size=large")
            case .photo:
                guard let file = log["file"] as? [String: Any],
                      let mime = file["mimeType"] as? String, mime.lowercased().hasPrefix("image/"),
                      let id = file["id"] as? String, DeepLinkValidator.isStrictAsciiDigits(id) else { continue }
                closest = (delta, "/messenger/v2/api/channel/\(channelId)/file/\(id)")
            }
        }
        return closest?.path
    }

    static func validatedImage(_ data: Data) -> Data? {
        guard data.count <= 16 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 50_000_000 / height,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        // Preserve the encoded frames, timing, loop count and transparency for NSImageView.
        return data
    }
}
