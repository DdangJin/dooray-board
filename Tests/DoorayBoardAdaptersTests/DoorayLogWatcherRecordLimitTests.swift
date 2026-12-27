import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayLogWatcher record limits")
struct DoorayLogWatcherRecordLimitTests {
    private static let limit = 1_048_576

    private func mapping(_ title: String, _ channelId: String) -> Data {
        Data("[info] 노티 :: {\"channelId\":\"\(channelId)\",\"title\":\"\(title)\"}\n".utf8)
    }

    private func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    @Test("A suffix cannot emit a mapping after the line overflowed in a prior read", arguments: [false, true])
    func rejectsOversizedSuffixAcrossReads(seedPrefix: Bool) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
            let discovered = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(_, let channelId, _, _) = event {
                    discovered.append(channelId)
                }
            }

            try Data().write(to: file)
            if !seedPrefix { watcher.seedForTesting() }
            try append(Data(repeating: 0x41, count: Self.limit + 1), to: file)
            if seedPrefix {
                watcher.seedForTesting()
            } else {
                watcher.readIncrementalForTesting()
            }
            try append(mapping("Oversized suffix", "94001"), to: file)
            try append(mapping("Next record", "94002"), to: file)
            watcher.readIncrementalForTesting()

            #expect(watcher.lookupChannelId(forTitle: "Oversized suffix") == nil)
            #expect(watcher.lookupChannelId(forTitle: "Next record") == "94002")
            #expect(discovered.elements == ["94002"])
        }
    }

    @Test("Startup rejects oversized lines with or without a final newline in the daily log", arguments: [false, true])
    func rejectsOversizedSeedRecords(rotated: Bool) throws {
        try withTempDirectory { dir in
            let current = dir.appendingPathComponent("log.log")
            let file = rotated ? dir.appendingPathComponent("2026-12-01.log") : current
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: current.path, callbackQueue: nil)

            // The final chunk contains both the first byte over the cap and the delimiter.
            let suffix = mapping("Oversized in one read", "94003")
            try Data(repeating: 0x41, count: Self.limit + 2 - suffix.count).write(to: file)
            try append(suffix, to: file)
            let accepted = mapping("At the limit", "94004")
            try append(Data(repeating: 0x41, count: Self.limit + 1 - accepted.count), to: file)
            try append(accepted, to: file)

            if rotated {
                // Leave a suffix in the final chunk after an earlier chunk overflowed.
                try append(Data(repeating: 0x41, count: Self.limit + 256 * 1024), to: file)
                try append(Data(mapping("Oversized at EOF", "94005").dropLast()), to: file)
                try mapping("First current record", "94006").write(to: current)
            }
            watcher.seedForTesting()

            #expect(watcher.lookupChannelId(forTitle: "Oversized in one read") == nil)
            #expect(watcher.lookupChannelId(forTitle: "At the limit") == "94004")
            if rotated {
                #expect(watcher.lookupChannelId(forTitle: "Oversized at EOF") == nil)
                #expect(watcher.lookupChannelId(forTitle: "First current record") == "94006")
            }
        }
    }

    @Test("Rotated seed reads the first complete record in the 8 MiB window but not a suffix",
          arguments: [true, false])
    func rotatedSeedKeepsRecordAtWindowBoundary(onRecordBoundary: Bool) throws {
        try withTempDirectory { dir in
            let current = dir.appendingPathComponent("log.log")
            let rotated = dir.appendingPathComponent("2026-12-01.log")
            let prefix = Data((onRecordBoundary ? "prefix\n" : "prefix ").utf8)
            var contents = prefix
            contents.append(mapping("Window start", "94008"))
            contents.append(mapping("Next record", "94009"))
            try contents.write(to: rotated)
            let handle = try FileHandle(forWritingTo: rotated)
            try handle.truncate(atOffset: UInt64(prefix.count + 8 * 1024 * 1024))
            try handle.close()
            try Data().write(to: current)

            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: current.path, callbackQueue: nil)
            watcher.seedForTesting()
            #expect(watcher.lookupChannelId(forTitle: "Next record") == "94009")
            #expect(watcher.lookupChannelId(forTitle: "Window start") == (onRecordBoundary ? "94008" : nil))
        }
    }

    @Test("Startup only learns room mappings from the last 8 MiB of either log", arguments: [false, true])
    func startupLimitsRoomMappingsToTail(rotated: Bool) throws {
        try withTempDirectory { dir in
            let current = dir.appendingPathComponent("log.log")
            let file = rotated ? dir.appendingPathComponent("2026-12-01.log") : current
            var beforeTail = mapping("Before seed window", "94010")
            beforeTail.append(Data("[info] TenantDataStore.data :: Set\n\"\" -> \"94010\"\n".utf8))
            try beforeTail.write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(beforeTail.count + 8 * 1024 * 1024))
            try handle.close()
            try append(Data([0x0A]), to: file)
            try append(mapping("Inside seed window", "94011"), to: file)
            if rotated { try Data().write(to: current) }

            let settings = InMemorySettingsStore()
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: current.path,
                                           settingsStore: settings, callbackQueue: nil)
            watcher.seedForTesting()

            #expect(watcher.lookupChannelId(forTitle: "Inside seed window") == "94011")
            #expect(watcher.lookupChannelId(forTitle: "Before seed window") == nil)
            #expect(settings.load().cachedTitleToChannelId == ["Inside seed window": "94011"])
            #expect(watcher.activeChannelId == (rotated ? nil : "94010"))
        }
    }

    @Test("A new file starts at a record boundary even if the old file overflowed", arguments: [false, true])
    func resetsDiscardOnFileChange(replaceInode: Bool) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
            try Data(repeating: 0x41, count: Self.limit + 1).write(to: file)
            watcher.seedForTesting()

            let next = mapping("New log first record", "94007")
            if replaceInode {
                try next.write(to: file, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: next)
            }
            watcher.readIncrementalForTesting()

            #expect(watcher.lookupChannelId(forTitle: "New log first record") == "94007")
        }
    }
}
