import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayLogWatcher record limits")
struct DoorayLogWatcherRecordLimitTests {
    private static let limit = 1_048_576

    /// A notification record whose title marks its channel as a possible thread.
    private func record(_ topic: String, _ channelId: String) -> Data {
        Data("[info] 노티 :: {\"channelId\":\"\(channelId)\",\"title\":\"테스트 | \(topic)\"}\n".utf8)
    }

    private func candidates(of watcher: DoorayLogWatcher) -> LockedArray<String> {
        let found = LockedArray<String>()
        watcher.onThreadCandidates = { ids, _ in ids.forEach(found.append) }
        return found
    }

    private func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    @Test("A suffix cannot report a channel after the line overflowed in a prior read", arguments: [false, true])
    func rejectsOversizedSuffixAcrossReads(seedPrefix: Bool) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
            let discovered = candidates(of: watcher)

            try Data().write(to: file)
            if !seedPrefix { watcher.seedForTesting() }
            try append(Data(repeating: 0x41, count: Self.limit + 1), to: file)
            if seedPrefix {
                watcher.seedForTesting()
            } else {
                watcher.readIncrementalForTesting()
            }
            try append(record("Oversized suffix", "94001"), to: file)
            try append(record("Next record", "94002"), to: file)
            watcher.readIncrementalForTesting()

            #expect(discovered.elements == ["94002"])
        }
    }

    @Test("Startup rejects oversized lines with or without a final newline", arguments: [false, true])
    func rejectsOversizedSeedRecords(endsMidRecord: Bool) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
            let discovered = candidates(of: watcher)

            // The final chunk contains both the first byte over the cap and the delimiter.
            let suffix = record("Oversized in one read", "94003")
            try Data(repeating: 0x41, count: Self.limit + 2 - suffix.count).write(to: file)
            try append(suffix, to: file)
            let accepted = record("At the limit", "94004")
            try append(Data(repeating: 0x41, count: Self.limit + 1 - accepted.count), to: file)
            try append(accepted, to: file)

            if endsMidRecord {
                // Leave a suffix in the final chunk after an earlier chunk overflowed.
                try append(Data(repeating: 0x41, count: Self.limit + 256 * 1024), to: file)
                try append(Data(record("Oversized at EOF", "94005").dropLast()), to: file)
            }
            watcher.seedForTesting()
            #expect(discovered.elements == ["94004"])

            try append(Data([0x0A]), to: file)
            try append(record("First later record", "94006"), to: file)
            watcher.readIncrementalForTesting()
            #expect(discovered.elements == ["94004", "94006"])
        }
    }

    @Test("A new file starts at a record boundary even if the old file overflowed", arguments: [false, true])
    func resetsDiscardOnFileChange(replaceInode: Bool) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
            let discovered = candidates(of: watcher)
            try Data(repeating: 0x41, count: Self.limit + 1).write(to: file)
            watcher.seedForTesting()

            let next = record("New log first record", "94007")
            if replaceInode {
                try next.write(to: file, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: next)
            }
            watcher.readIncrementalForTesting()

            #expect(discovered.elements == ["94007"])
        }
    }
}
