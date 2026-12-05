import Foundation

@MainActor
final class TerminalInitializationGate {
    private var outputCount = 0
    private var generation = UUID()
    private var completion: ((Bool) -> Void)?
    private var quietTimer: Timer?
    private var timeoutTimer: Timer?

    func begin(completion: @escaping (Bool) -> Void) {
        cancel()
        self.completion = completion
        let token = generation
        let timer = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
            guard let self, self.generation == token else { return }
            self.finish()
        }
        RunLoop.main.add(timer, forMode: .common)
        timeoutTimer = timer
    }

    func receivedOutput(byteCount: Int) {
        guard completion != nil, byteCount > 0 else { return }
        outputCount += 1
        if outputCount >= 4 {
            finish()
            return
        }
        // PTY fragmentation does not indicate shell readiness. A complete
        // short prompt must also reveal after output settles.
        quietTimer?.invalidate()
        let token = generation
        let timer = Timer(timeInterval: 0.05, repeats: false) { [weak self] _ in
            guard let self, self.generation == token else { return }
            self.finish()
        }
        RunLoop.main.add(timer, forMode: .common)
        quietTimer = timer
    }

    func cancel() {
        generation = UUID()
        quietTimer?.invalidate()
        timeoutTimer?.invalidate()
        quietTimer = nil
        timeoutTimer = nil
        completion = nil
        outputCount = 0
    }

    private func finish() {
        let action = completion
        let hadOutput = outputCount > 0
        cancel()
        action?(hadOutput)
    }

    deinit {
        quietTimer?.invalidate()
        timeoutTimer?.invalidate()
    }
}
