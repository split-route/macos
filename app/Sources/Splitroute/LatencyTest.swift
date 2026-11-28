import Foundation

/// What a latency test of the active server found.
struct LatencyResult: Equatable {
    /// The server it measured (a result for another server is not shown).
    var server: String
    /// The median of the answered probes, in ms; nil when none answered.
    var ms: Int?
    /// The mean difference between consecutive answered probes, in ms; nil with fewer than two.
    var jitter: Int?
    /// The share of probes that got no answer, 0...1. With the connect method a probe is a request, not a packet.
    var loss: Double
    var sent: Int
    /// Every probe failed: the reason the last one gave ("Timeout", "Blocked by the kill switch").
    var failure: String?
    var at: Date

    static func summarize(_ probes: [TunnelTest], server: String, at: Date) -> LatencyResult {
        var ms: [Int] = []
        var lastFailure: String?
        for p in probes {
            switch p {
            case .ms(let v): ms.append(v)
            case .failed(let why, _): lastFailure = why
            }
        }
        let sorted = ms.sorted()
        let median = sorted.isEmpty ? nil : sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        let jitter = ms.count < 2 ? nil : zip(ms, ms.dropFirst()).map { abs($1 - $0) }.reduce(0, +) / (ms.count - 1)
        return LatencyResult(server: server, ms: median, jitter: jitter, loss: probes.isEmpty ? 0 : Double(probes.count - ms.count) / Double(probes.count),
                             sent: probes.count, failure: ms.isEmpty ? lastFailure : nil, at: at)
    }

    /// The band a time falls in, for the gauge, its label and color. Wider than an ICMP ping's bands: the default method times a
    /// request through the server, usually a few hundred ms (the Servers page's pill: green under 300, red over 1000).
    enum Quality: String { case excellent = "Excellent", good = "Good", fair = "Fair", poor = "Poor" }
    static func quality(_ ms: Int) -> Quality { ms < 150 ? .excellent : ms < 300 ? .good : ms < 1000 ? .fair : .poor }
    /// How full the gauge is: the square root of a share of 1 s, so the common 50-500 ms spread across it.
    static func gauge(_ ms: Int) -> Double { min(max(Double(ms) / 1000, 0), 1).squareRoot() }
}

/// Home's latency test: `probes` requests through the active server, one after another, the way Settings > Advanced says to test
/// (method, address, timeout). Its own object, so each probe's progress redraws the latency card only.
@MainActor
final class LatencyTest: ObservableObject {
    static let probes = 10
    /// How often it runs by itself while a connection stays up.
    static let every: TimeInterval = 600

    @Published private(set) var result: LatencyResult?
    /// 0...1 while a test runs, nil otherwise.
    @Published private(set) var progress: Double?
    /// The newest answered probe while running, for the gauge.
    @Published private(set) var latest: Int?
    private var task: Task<Void, Never>?
    /// The connection and server of the last test, and when it started: a new one runs at once, the same one after `every`.
    private var lastKey: String?
    private var lastStart = Date.distantPast

    var running: Bool { progress != nil }

    /// Tests the tunnel `coreID` (named `server`). `still` is asked before and after every probe: false (disconnected, another
    /// server selected) stops the test and records nothing.
    /// Runs when the connection or the server changed since the last test, or `every` has passed (from the poll).
    /// `force`: run now whatever the time (the Run button).
    func runIfDue(coreID: String, server: String, openVPN: Bool, connectedSince: Date, force: Bool = false, still: @escaping @MainActor () -> Bool) {
        let key = "\(server)|\(connectedSince.timeIntervalSince1970)"
        guard task == nil, force || key != lastKey || Date().timeIntervalSince(lastStart) >= Self.every else { return }
        lastKey = key
        lastStart = Date()
        run(coreID: coreID, server: server, openVPN: openVPN, still: still)
    }

    private func run(coreID: String, server: String, openVPN: Bool, still: @escaping @MainActor () -> Bool) {
        guard task == nil else { return }
        progress = 0
        latest = nil
        task = Task { [weak self] in
            defer { if !Task.isCancelled { self?.task = nil; self?.progress = nil } } // a cancel already cleared them (and a new test may be running)
            let o = AppModel.testOptions
            var probes: [TunnelTest] = []
            for i in 0..<Self.probes {
                guard !Task.isCancelled, still() else { return }
                let p: TunnelTest
                do {
                    let r = try await ServiceClient.test([coreID], method: o.method.rawValue, url: o.address(openVPN: openVPN), timeout: o.timeout)[coreID]
                    if r?.error == AppModel.vpnOffMessage { return }
                    p = r.map { r in r.error.map { .failed($0, detail: r.detail) } ?? .ms(r.ms ?? 0) } ?? .failed("No answer", detail: nil)
                } catch {
                    p = .failed(error.localizedDescription, detail: nil)
                }
                guard !Task.isCancelled, still(), let self else { return }
                probes.append(p)
                if case .ms(let v) = p { self.latest = v }
                self.progress = Double(i + 1) / Double(Self.probes)
                // The first three all failed: the rest would too (a timeout each), so stop and say why.
                if probes.count == 3, !probes.contains(where: { if case .ms = $0 { return true } else { return false } }) { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, !probes.isEmpty else { return }
            self.result = LatencyResult.summarize(probes, server: server, at: Date())
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        progress = nil
    }
}
