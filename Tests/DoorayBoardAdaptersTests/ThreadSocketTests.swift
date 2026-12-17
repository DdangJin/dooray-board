@testable import DoorayBoardAdapters
import Foundation
import Testing

struct ThreadSocketTests {
    @Test func parsesOnlyThreadChangesAndOwnReadUpdates() {
        #expect(events(#"{"type":"channel log","action":"create","content":{"channelId":"101","parentChannelId":"202","seq":"33"}}"#) == [.changed(channelId: "101", seq: 33)])
        #expect(events(#"{"type":"channelLogCreate","content":{"channelId":"101","parentChannelId":"202","seq":0}}"#) == [.changed(channelId: "101")])
        #expect(events(#"{"type":"channelCreate","contents":[{"channelId":"102","type":"thread"},{"channelId":"103","type":"group"}]}"#) == [.changed(channelId: "102")])
        #expect(events(#"{"type":"threadChannelMember","action":"join","contents":[{"channelId":"104","memberIds":["1","7"]},{"channelId":"105","memberIds":["8"]},{"channelId":"106"}]}"#) == [.changed(channelId: "104")])
        #expect(events(#"{"type":"channel member read seq update","contents":[{"channelId":"107","memberId":"7","readSeq":9223372036854775807},{"channelId":"108","memberId":"07","readSeq":30},{"channelId":"109","memberId":"7","readSeq":"25"}]}"#) == [.read(channelId: "107", through: .max), .read(channelId: "109", through: 25)])
    }

    @Test func logsOneReceiptPerThreadWithoutPayloadOrMemberIDs() {
        let logger = StubLogger()
        func receive(_ json: String) -> [ThreadSocketEvent] {
            ThreadSocket.decode(Data(json.utf8), memberId: "7", logger: logger).events
        }
        #expect(receive(#"{"type":"channelLogCreate","content":{"channelId":"101","text":"private"}}"#).isEmpty)
        #expect(receive(#"{"type":"channelLogCreate","contents":[{"channelId":"102","parentChannelId":"101","text":"private","seq":3},{"channelId":"103","parentChannelId":"101","seq":4}]}"#).count == 2)
        #expect(receive(#"{"type":"threadChannelMemberLeave","content":{"channelId":"102","memberId":"8"}}"#).isEmpty)
        #expect(receive(#"{"type":"threadChannelMemberLeave","content":{"channelId":"102","memberId":"7"}}"#) == [.unfollowed(channelId: "102")])
        #expect(receive(#"{"type":"channelMemberReadSeqUpdate","content":{"channelId":"102","memberId":"7","readSeq":4}}"#).count == 1)
        #expect(logger.messages == [
            "[thread-socket-rx] level=info event=channelLogCreate seq=3 threadId=102",
            "[thread-socket-rx] level=info event=channelLogCreate seq=4 threadId=103",
            "[thread-socket-rx] level=info event=threadChannelMemberLeave threadId=102",
            "[thread-socket-rx] level=info event=channelMemberReadSeqUpdate channelId=102 readSeq=4",
        ])
    }

    @Test func ignoresMalformedFramesAndRowsWithoutLosingValidNeighbors() {
        #expect(events("not JSON").isEmpty)
        #expect(events(#"{"type":"channelLogCreate","action":null,"content":null,"contents":{"channelId":"101","parentChannelId":"202","seq":4}}"#) == [.changed(channelId: "101", seq: 4)])
        #expect(events(#"[{"type":"channelCreate","content":{"channelId":"101","type":"thread"}}]"#).isEmpty)
        #expect(events(#"{"type":"channelLogCreate","contents":[{"channelId":"101"},{"channelId":"102","parentChannelId":""},{"channelId":"103?x","parentChannelId":"200"},{"channelId":"１０４","parentChannelId":"200"},{"channelId":105,"parentChannelId":"200"},null,{"channelId":"106","parentChannelId":"200"}]}"#) == [.changed(channelId: "106")])
        #expect(events(#"{"type":"channelMemberReadSeqUpdate","contents":[{"channelId":"110","memberId":"7","readSeq":true},{"channelId":"111","memberId":"7","readSeq":1.5},{"channelId":"112","memberId":"7","readSeq":9223372036854775808},{"channelId":"113","memberId":"7","readSeq":-1},{"channelId":"114","memberId":"7","seq":10}]}"#).isEmpty)
    }

    @Test func recognizesOnlyPongEnvelopesAsHeartbeatReplies() {
        #expect(ThreadSocket.decode(Data(#"{"type":"pong"}"#.utf8), memberId: "7").pong)
        #expect(!ThreadSocket.decode(Data(#"{"type":"ping","content":{"type":"pong"}}"#.utf8), memberId: "7").pong)
    }

    @Test(.timeLimit(.minutes(1))) func rejectedHandshakeLogsRetryWithoutRequestDetails() async throws {
        let logger = StubLogger()
        let (delays, waits) = AsyncStream<Duration>.makeStream()
        let (hold, release) = AsyncStream<Void>.makeStream()
        let socket = ThreadSocket(logger: logger, authorize: {
            var request = URLRequest(url: URL(string: "https://example.invalid/private?token=private-value")!)
            request.setValue("SESSION=private-cookie", forHTTPHeaderField: "Cookie")
            return (request, "543210")
        }, sleep: { delay in
            waits.yield(delay)
            var iterator = hold.makeAsyncIterator()
            _ = await iterator.next()
        })
        defer { release.finish(); socket.stop() }
        socket.start { _ in Issue.record("Rejected request reported a connection") }
        var iterator = delays.makeAsyncIterator()
        let delay = try #require(await iterator.next())
        socket.stop()
        socket.stop()
        #expect(delay == .seconds(1))
        #expect(logger.messages == [
            "[thread-socket] level=info event=connecting",
            "[thread-socket] level=warning event=connectFailed reason=authorization retrySeconds=1",
            "[thread-socket] level=info event=stopped",
        ])
    }

    @Test(.timeLimit(.minutes(1))) func retriesWithFreshAuthorizationAndCancelsPendingBackoffOnStop() async throws {
        let (retries, waits) = AsyncStream<Retry>.makeStream()
        let (cancellations, cancelled) = AsyncStream<Void>.makeStream()
        let authorizationCount = LockedBox(0)
        let socket = ThreadSocket(authorize: {
            authorizationCount.withLock { $0 += 1 }
            return nil
        }, sleep: { delay in
            let (release, resume) = AsyncStream<Void>.makeStream()
            waits.yield(Retry(delay: delay, resume: resume))
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled { cancelled.yield(()) }
        })
        defer { socket.stop() }
        socket.start { _ in Issue.record("An unauthorized attempt cannot emit socket events") }

        var iterator = retries.makeAsyncIterator()
        for (attempt, delay) in [1, 2, 4, 8, 16, 32, 60, 60].enumerated() {
            let retry = try #require(await iterator.next())
            #expect(retry.delay == .seconds(delay))
            #expect(authorizationCount.value == attempt + 1)
            retry.resume.yield(())
        }
        _ = try #require(await iterator.next())
        socket.stop()
        var cancellation = cancellations.makeAsyncIterator()
        _ = try #require(await cancellation.next())

        socket.start { _ in Issue.record("An unauthorized attempt cannot emit socket events") }
        let restarted = try #require(await iterator.next())
        #expect(restarted.delay == .seconds(1))
    }

    @Test(.timeLimit(.minutes(1))) func stopCancelsInFlightAuthorization() async throws {
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (cancellations, cancelled) = AsyncStream<Void>.makeStream()
        let (blockedAuthorization, unblock) = AsyncStream<Void>.makeStream()
        let socket = ThreadSocket(authorize: {
            started.yield(())
            var iterator = blockedAuthorization.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled { cancelled.yield(()) }
            return nil
        })
        defer {
            socket.stop()
            unblock.finish()
        }
        socket.start { _ in Issue.record("A cancelled authorization cannot emit socket events") }
        var start = starts.makeAsyncIterator()
        _ = try #require(await start.next())
        socket.stop()
        var cancellation = cancellations.makeAsyncIterator()
        _ = try #require(await cancellation.next())
    }

    private struct Retry: Sendable {
        let delay: Duration
        let resume: AsyncStream<Void>.Continuation
    }

    private func events(_ json: String) -> [ThreadSocketEvent] {
        ThreadSocket.decode(Data(json.utf8), memberId: "7").events
    }
}
