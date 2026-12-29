@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Messages changed before they are identified")
struct RecentOriginalsTests {
    private func row(_ seq: Int64, _ text: String, flags: Int = 0, room: String = "201") -> [String: Any] {
        ["id": "m\(seq)", "channelId": room, "seq": seq, "text": text, "type": 0, "flags": flags,
         "senderId": "901", "sentAt": 1_796_173_200_000 + seq]
    }

    private func texts(_ rows: [[String: Any]]) -> [String] { rows.compactMap { $0["text"] as? String } }

    @Test func restoresEditedAndDeletedRows() {
        let originals = RecentOriginals()
        for seq in Int64(5)...7 { originals.record(row(seq, "원문 \(seq)"), channelId: "201", seq: seq) }
        let edited = [row(4, "이전"), row(5, "고친 글", flags: 2), row(7, "원문 7")]
        #expect(texts(originals.restore(edited, channelId: "201", hasPrev: true)) == ["이전", "원문 5", "원문 7"])
        originals.markDeleted(channelId: "201", seq: 6)
        #expect(texts(originals.restore(edited, channelId: "201", hasPrev: true)) == ["이전", "원문 5", "원문 6", "원문 7"])
        #expect(texts(originals.restore(edited, channelId: "202", hasPrev: true)) == ["이전", "고친 글", "원문 7"])
        // The missing row precedes this page, so adding it would claim coverage the page does not have.
        #expect(texts(originals.restore([row(7, "원문 7")], channelId: "201", hasPrev: true)) == ["원문 7"])
        #expect(texts(originals.restore([row(7, "원문 7")], channelId: "201", hasPrev: false)) == ["원문 6", "원문 7"])
        #expect(texts(originals.restore([], channelId: "201", hasPrev: false)) == ["원문 6"])
        originals.removeAll()
        #expect(texts(originals.restore(edited, channelId: "201", hasPrev: true)) == ["이전", "고친 글", "원문 7"])
    }

    @Test("A deleted message that a thread hangs from stays as an empty row and gets its text back")
    func restoresBlankedThreadRoot() {
        let originals = RecentOriginals()
        originals.record(row(4, "글타래 원글"), channelId: "201", seq: 4)
        let blanked = originals.restore([row(4, "", flags: 3)], channelId: "201", hasPrev: false)
        #expect(texts(blanked) == ["글타래 원글"])
    }

    @Test("An edited app message keeps its original translations, and reports the edit in the user's language")
    func translatedEdit() {
        func texts(_ time: Int) -> String { #""text":"Meeting at \#(time)","texts":{"en":"Meeting at \#(time)","ko":"회의는 \#(time)시"}"# }
        let originals = RecentOriginals()
        func events(_ action: String, _ time: Int, flags: Int) -> [ThreadSocketEvent] {
            let json = #"{"type":"channelLog","action":"\#(action)","content":{"channelId":"201","id":"m6","seq":6,"flags":\#(flags),"type":6,\#(texts(time)),"senderId":"901"}}"#
            return ThreadSocket.decode(Data(json.utf8), memberId: "7", originals: originals, languages: ["ko-KR"]).events
        }
        #expect(events("create", 3, flags: 0) == [.message(channelId: "201", seq: 6)])
        #expect(events("update", 4, flags: 2) == [.messageChanged(MessageChange(channelId: "201", seq: 6, kind: .edited("회의는 4시")))])
        let edited: [String: Any] = ["id": "m6", "channelId": "201", "seq": 6, "flags": 2, "type": 6, "text": "회의는 4시",
                                     "texts": ["en": "Meeting at 4", "ko": "회의는 4시"]]
        let restored = originals.restore([edited], channelId: "201", hasPrev: false)
        #expect(self.texts(restored) == ["회의는 3시"])
        #expect((restored.first?["texts"] as? [String: String])?["en"] == "Meeting at 3")
    }

    @Test func forgetsOldAndExcessMessages() {
        let now = LockedBox<TimeInterval>(0)
        let originals = RecentOriginals(uptime: { now.value })
        originals.record(row(1, "원문 1"), channelId: "201", seq: 1)
        now.value = RecentOriginals.retention + 1
        originals.record(row(2, "원문 2"), channelId: "201", seq: 2)
        let page = [row(1, "고친 1", flags: 2), row(2, "고친 2", flags: 2)]
        #expect(texts(originals.restore(page, channelId: "201", hasPrev: false)) == ["고친 1", "원문 2"])
        for seq in 10..<Int64(10 + RecentOriginals.limit) { originals.record(row(seq, "다른 방", room: "202"), channelId: "202", seq: seq) }
        #expect(texts(originals.restore(page, channelId: "201", hasPrev: false)) == ["고친 1", "고친 2"])
    }

    @Test("Socket frames report edits, deletions and renames, but not link previews")
    func socketFrames() {
        let originals = RecentOriginals()
        func events(_ json: String) -> [ThreadSocketEvent] {
            ThreadSocket.decode(Data(json.utf8), memberId: "7", originals: originals).events
        }
        func change(_ room: String, _ seq: Int64, _ kind: MessageChange.Kind) -> [ThreadSocketEvent] {
            [.messageChanged(MessageChange(channelId: room, seq: seq, kind: kind))]
        }
        #expect(events(#"{"type":"channelLog","action":"create","content":{"channelId":"201","id":"m6","seq":6,"flags":0,"type":0,"text":"회의는 3시입니다","senderId":"901","sentAt":1796173206000}}"#)
            == [.message(channelId: "201", seq: 6)])
        #expect(events(#"{"type":"channelLog","action":"update","content":{"channelId":"201","id":"m6","seq":6,"flags":0,"type":0,"text":"회의는 3시입니다","attachments":[{"title":"미리보기"}]}}"#).isEmpty)
        #expect(events(#"{"type":"channelLog","action":"update","content":{"channelId":"201","id":"m6","seq":6,"flags":2,"type":0,"text":"[@홍길동](dooray://1/members/2) 회의는\r\n4시입니다"}}"#)
            == change("201", 6, .edited("@홍길동 회의는\n4시입니다")))
        #expect(events(#"{"type":"channelLog","action":"update","content":{"channelId":"880","parentChannelId":"201","id":"m3","seq":3,"flags":2,"type":0,"text":"고친 답글"}}"#)
            == change("880", 3, .edited("고친 답글")))
        #expect(events(#"{"type":"channelLog","action":"delete","content":{"channelId":"201","id":"m6","seq":6,"flags":1,"lastSeq":5}}"#)
            == change("201", 6, .deleted))
        #expect(events(#"{"type":"channelLog","action":"delete","content":{"channelId":"201","id":"m6"}}"#).isEmpty)
        #expect(events(#"{"type":"channel","action":"update","content":{"channelId":"201","title":"새 이름","description":""}}"#)
            == [.renamed(channelId: "201", title: "새 이름")])
        #expect(events(#"{"type":"channel","action":"update","content":{"channelId":"201","title":" "}}"#).isEmpty)
        #expect(texts(originals.restore([], channelId: "201", hasPrev: false)) == ["회의는 3시입니다"])
    }
}
