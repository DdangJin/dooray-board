import Foundation

@MainActor
final class MaintenanceTimer {
    private let register: (Timer) -> Void
    private var timer: Timer?

    init(register: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) }) {
        self.register = register
    }

    func schedule(now: Date, wakeDelay: TimeInterval, onTick: @escaping @MainActor () -> Void) {
        let delay = max(5.0, wakeDelay)
        let deadline = now.addingTimeInterval(delay)
        // Renders can bring maintenance forward, but must never push an armed wake back.
        if let timer, timer.fireDate <= deadline { return }
        cancel()
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                onTick()
            }
        }
        timer.tolerance = min(30.0, max(2.0, delay * 0.1))
        self.timer = timer
        register(timer)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}
