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
        var closestSticker: (delta: Double, path: String)?
        var photoID: String?
        let photoName = item.cleanBody.hasPrefix("[사진] ") ? String(item.cleanBody.dropFirst("[사진] ".count)) : nil
        let delivered = item.deliveredDate.timeIntervalSince1970 * 1000
        for log in logs {
            guard let sent = log["sentAt"] as? NSNumber,
                  (log["channelId"] as? String ?? channelId) == channelId else { continue }
            let delta = abs(sent.doubleValue - delivered)
            guard delta <= 5000 else { continue }
            let member = (log["sender"] as? [String: Any])?["member"] as? [String: Any]
            if let sender = item.sender, let name = log["senderName"] as? String ?? member?["name"] as? String,
               !name.isEmpty, name != sender { continue }
            // Never follow a prefixUrl or file URL supplied by a message with the session cookie.
            switch kind {
            case .sticker:
                guard delta < (closestSticker?.delta ?? .infinity),
                      log["type"] as? Int == 5, let text = log["text"] as? String,
                      let sticker = try? JSONDecoder().decode(Sticker.self, from: Data(text.utf8)),
                      sticker.stickerPackId >= 0, DeepLinkValidator.isStrictAsciiDigits(sticker.stickerId) else { continue }
                closestSticker = (delta, "/messenger/v1/api/stickers/\(sticker.stickerPackId)/\(sticker.stickerId)?size=large")
            case .photo:
                guard let file = log["file"] as? [String: Any],
                      let mime = file["mimeType"] as? String, mime.lowercased().hasPrefix("image/"),
                      let id = file["id"] as? String, DeepLinkValidator.isStrictAsciiDigits(id) else { continue }
                if let logID = item.channelLogId, log["id"] as? String != logID { continue }
                if let seq = item.channelSeq, (log["seq"] as? NSNumber)?.int64Value != seq { continue }
                if item.channelLogId == nil, item.channelSeq == nil, let photoName {
                    let name = file["fileName"] as? String ?? file["title"] as? String
                    guard name == photoName else { continue }
                }
                // An OS placeholder can stand for either of two nearby photos.
                if let photoID, photoID != id { return nil }
                photoID = id
            }
        }
        if let photoID { return "/messenger/v2/api/channel/\(channelId)/file/\(photoID)" }
        return closestSticker?.path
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
