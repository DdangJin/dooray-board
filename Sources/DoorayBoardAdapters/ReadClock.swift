import DoorayBoardCore
import Foundation

/// Process-local validity of wall-clock evidence used for read sync.
public final class ReadClock: @unchecked Sendable {
    struct Sample {
        let date: Date
        let generation: UInt64
        let generationBeganAt: Date?
        fileprivate let elapsedBefore: Duration
        fileprivate let elapsedAfter: Duration

        func startupCutoff(for startup: Sample) -> Date {
            guard generation != startup.generation else { return startup.date }
            // Use the shortest elapsed time between the wall samples so that a
            // pause during either reading cannot move the cutoff before startup.
            let elapsed = (elapsedBefore - startup.elapsedAfter).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            return min(startup.date, date.addingTimeInterval(-seconds))
        }
    }

    private let clock: any ClockPort
    private let elapsed: @Sendable () -> Duration
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private var generation: UInt64 = 0
    private var generationBeganAt: Date?
    private var previous: (date: Date, elapsedAfter: Duration)?

    public init(clock: any ClockPort, notificationCenter: NotificationCenter = .default, elapsed: (@Sendable () -> Duration)? = nil) {
        self.clock = clock
        let origin = ContinuousClock.now
        self.elapsed = elapsed ?? { origin.duration(to: .now) }
        self.notificationCenter = notificationCenter
        observer = notificationCenter.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: nil) { [weak self] _ in
            // The notification provides no direction. Invalidate without relying on the next sample
            // still being behind the previous one (or on the main queue processing UI updates).
            self?.invalidate()
        }
    }

    deinit {
        if let observer { notificationCenter.removeObserver(observer) }
    }

    private func invalidate() {
        lock.withLock {
            let date = clock.now()
            beginGeneration(at: date)
            previous = (date, elapsed())
        }
    }

    private func beginGeneration(at date: Date) {
        generation &+= 1
        generationBeganAt = date
    }

    func sample() -> (date: Date, generation: UInt64) {
        let sample = sampleWithElapsed()
        return (sample.date, sample.generation)
    }

    func sampleWithElapsed() -> Sample {
        lock.withLock {
            let elapsedBefore = elapsed()
            let date = clock.now()
            let elapsedAfter = elapsed()
            if let previous {
                let wallAdvance = date.timeIntervalSince(previous.date)
                // Bracket each wall reading: scheduling between reads cannot inflate this lower bound.
                let elapsedAdvance = elapsedBefore - previous.elapsedAfter
                if wallAdvance < 0 || .seconds(wallAdvance) + .milliseconds(250) < elapsedAdvance {
                    beginGeneration(at: date)
                }
            }
            previous = (date, elapsedAfter)
            return Sample(date: date, generation: generation, generationBeganAt: generationBeganAt,
                          elapsedBefore: elapsedBefore, elapsedAfter: elapsedAfter)
        }
    }
}
