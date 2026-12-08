import Foundation
import Testing
@testable import QuotaBar

/// URLProtocol stub for the live source. Handlers are keyed by request URL, so tests that run
/// in parallel never share one. No test here touches the real gateway.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int = 200
        var body: Data = Data()

        static func json(_ text: String) -> Reply { Reply(body: Data(text.utf8)) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) throws -> Reply] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    static func install(for url: URL, _ handler: @escaping @Sendable (URLRequest) throws -> Reply) {
        lock.lock(); defer { lock.unlock() }
        handlers[url.absoluteString] = handler
        counts[url.absoluteString] = 0
    }

    static func uninstall(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        handlers[url.absoluteString] = nil
        counts[url.absoluteString] = nil
    }

    /// Number of requests the stub answered for `url`.
    static func requestCount(_ url: URL) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[url.absoluteString] ?? 0
    }

    private static func take(for url: URL?) -> (@Sendable (URLRequest) throws -> Reply)? {
        guard let key = url?.absoluteString else { return nil }
        lock.lock(); defer { lock.unlock() }
        counts[key, default: 0] += 1
        return handlers[key]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.take(for: request.url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let reply = try handler(request)
            let url = request.url ?? LiveQuotaSource.endpoint
            let response = HTTPURLResponse(url: url, statusCode: reply.status,
                                           httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Each test gets its own stub URL, so nothing here is order-dependent.
enum StubGateway {
    static func url(_ name: String) -> URL {
        URL(string: "http://127.0.0.1:13425/v1/magpie/quotas/\(name)")!
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // A stub that throws is what models a timeout; this only bounds a stuck stub.
        config.timeoutIntervalForRequest = 2
        return URLSession(configuration: config)
    }

    static func source(_ url: URL, token: String? = "stub-token") -> LiveQuotaSource {
        LiveQuotaSource(endpoint: url, timeout: 2, session: session(), token: { token })
    }
}

private let oneAccountJSON = #"""
{"data":[{"provider":"claude","name":"Claude","plan":"Claude Max",
"windows":[{"name":"5 hours","used":57.5,"remaining":42.5,"resetsAt":"2026-11-05T21:49:00Z"}]}]}
"""#

@Suite struct LiveQuotaSourceTests {
    @Test func sendsBearerToken() async throws {
        let url = StubGateway.url("auth-header")
        let seen = HeaderBox()
        StubURLProtocol.install(for: url) { request in
            seen.value = request.value(forHTTPHeaderField: "Authorization")
            return .json(oneAccountJSON)
        }
        defer { StubURLProtocol.uninstall(url) }

        _ = try await StubGateway.source(url).fetch()
        #expect(seen.value == "Bearer stub-token")
    }

    @Test func missingTokenFailsWithoutRequest() async throws {
        let url = StubGateway.url("no-token")
        StubURLProtocol.install(for: url) { _ in .json(oneAccountJSON) }
        defer { StubURLProtocol.uninstall(url) }

        do {
            _ = try await StubGateway.source(url, token: nil).fetch()
            Issue.record("expected noToken")
        } catch QuotaSourceError.noToken {
            // expected
        }
        #expect(StubURLProtocol.requestCount(url) == 0)
    }

    @Test func decodesSuccessResponse() async throws {
        let url = StubGateway.url("success")
        StubURLProtocol.install(for: url) { _ in .json(oneAccountJSON) }
        defer { StubURLProtocol.uninstall(url) }

        let payload = try await StubGateway.source(url).fetch()
        #expect(payload.data.count == 1)
        #expect(payload.data[0].provider == "claude")
        #expect(payload.data[0].windows[0].remaining == 42.5)
        #expect(payload.data[0].windows[0].resetsAt != nil)
    }

    @Test func refusedConnectionIsUnreachable() async throws {
        let url = StubGateway.url("refused")
        StubURLProtocol.install(for: url) { _ in throw URLError(.cannotConnectToHost) }
        defer { StubURLProtocol.uninstall(url) }

        do {
            _ = try await StubGateway.source(url).fetch()
            Issue.record("connection refusal must throw")
        } catch {
            #expect(TransportIssue(error) == .unreachable)
        }
    }

    @Test func nonSuccessStatusIsHTTPIssue() async throws {
        let url = StubGateway.url("http500")
        StubURLProtocol.install(for: url) { _ in
            StubURLProtocol.Reply(status: 500, body: Data("{}".utf8))
        }
        defer { StubURLProtocol.uninstall(url) }

        do {
            _ = try await StubGateway.source(url).fetch()
            Issue.record("HTTP 500 must throw")
        } catch {
            #expect(TransportIssue(error) == .http(500))
        }
    }

    @Test func unreadableBodyIsMalformed() async throws {
        let url = StubGateway.url("malformed")
        StubURLProtocol.install(for: url) { _ in .json(#"{"data":"not a list"}"#) }
        defer { StubURLProtocol.uninstall(url) }

        do {
            _ = try await StubGateway.source(url).fetch()
            Issue.record("malformed body must throw")
        } catch {
            #expect(TransportIssue(error) == .malformed)
        }
    }

    @Test func unauthorizedInvalidatesCachedTokenAndRetriesOnce() async throws {
        let url = StubGateway.url("auth-retry")
        StubURLProtocol.install(for: url) { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return .json(oneAccountJSON)
            }
            return StubURLProtocol.Reply(status: 401, body: Data("{}".utf8))
        }
        defer { StubURLProtocol.uninstall(url) }

        let tokenState = HeaderBox()
        tokenState.value = "stale-token"
        let source = LiveQuotaSource(
            endpoint: url,
            timeout: 2,
            session: StubGateway.session(),
            token: { tokenState.value },
            invalidateToken: { tokenState.value = "fresh-token" }
        )

        let payload = try await source.fetch()
        #expect(payload.data.count == 1)
        #expect(StubURLProtocol.requestCount(url) == 2)
    }
}

@MainActor @Suite struct QuotaStoreTests {
    @Test func firstSuccessIsContent() async throws {
        let url = StubGateway.url("store-content")
        StubURLProtocol.install(for: url) { _ in .json(oneAccountJSON) }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        #expect(store.state == .loading)
        await store.refresh().value
        #expect(store.isRefreshing == false)
        guard case .content(let snapshot) = store.state else {
            Issue.record("expected content, got \(store.state)")
            return
        }
        #expect(snapshot.accounts.count == 1)
    }

    @Test func firstFailureWithoutDataIsError() async throws {
        let url = StubGateway.url("store-first-refused")
        StubURLProtocol.install(for: url) { _ in throw URLError(.cannotConnectToHost) }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        await store.refresh().value
        #expect(store.state == .error(.unreachable))
    }

    @Test func timeoutKeepsLastSnapshotAsStale() async throws {
        let url = StubGateway.url("store-timeout")
        let phase = Phase()
        StubURLProtocol.install(for: url) { _ in
            if phase.matches(1) { return .json(oneAccountJSON) }
            throw URLError(.timedOut)
        }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        await store.refresh().value
        let good = try #require(store.state.snapshot)
        #expect(store.state == .content(good))

        phase.set(2)
        await store.refresh().value
        guard case .stale(let kept, let issue) = store.state else {
            Issue.record("expected stale, got \(store.state)")
            return
        }
        #expect(issue == .timedOut)
        #expect(kept == good)  // accounts and fetchedAt unchanged
        #expect(store.isRefreshing == false)
    }

    @Test func emptyPayloadIsEmptyStateAndLaterFailureIsError() async throws {
        let url = StubGateway.url("store-empty")
        let phase = Phase()
        StubURLProtocol.install(for: url) { _ in
            if phase.matches(1) { return .json(#"{"data":[]}"#) }
            throw URLError(.cannotConnectToHost)
        }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        await store.refresh().value
        guard case .empty = store.state else {
            Issue.record("expected empty, got \(store.state)")
            return
        }
        #expect(store.state.snapshot == nil)

        phase.set(2)
        await store.refresh().value
        #expect(store.state == .error(.unreachable))  // there is no list to keep visible
    }

    @Test func supersededRefreshNeverReportsAnError() async throws {
        let url = StubGateway.url("store-supersede")
        StubURLProtocol.install(for: url) { _ in
            Thread.sleep(forTimeInterval: 0.2)  // keep the first attempt in flight
            return .json(oneAccountJSON)
        }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        let first = store.refresh()
        let second = store.refresh()  // cancels the first
        await first.value
        // URLSession surfaces cancellation as URLError(.cancelled): it must not become state.
        if case .error(let issue) = store.state { Issue.record("superseded attempt reported \(issue)") }
        await second.value
        #expect(store.isRefreshing == false)
        #expect(store.state.snapshot != nil)
    }

    @Test func autoRefreshRefetchesOnIntervalAndStops() async throws {
        let url = StubGateway.url("store-loop")
        StubURLProtocol.install(for: url) { _ in .json(oneAccountJSON) }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        store.startAutoRefresh(interval: 0.05)
        for _ in 0..<200 where StubURLProtocol.requestCount(url) < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(StubURLProtocol.requestCount(url) >= 3)
        #expect(store.state.snapshot != nil)

        store.stopAutoRefresh()
        let settled = StubURLProtocol.requestCount(url)
        try await Task.sleep(for: .milliseconds(300))
        #expect(StubURLProtocol.requestCount(url) == settled)
    }
}

@MainActor @Suite struct QuotaStoreCadenceTests {
    @Test func openingRefreshesOnlyWhenTheDataIsOld() async throws {
        let url = StubGateway.url("store-open")
        StubURLProtocol.install(for: url) { _ in .json(oneAccountJSON) }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        store.panelDidOpen()  // no data yet: fetch now
        #expect(store.isRefreshing)
        for _ in 0..<200 where store.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(StubURLProtocol.requestCount(url) == 1)

        store.panelDidClose()
        store.panelDidOpen()  // fresh (well under 30 s): no extra fetch
        #expect(store.isRefreshing == false)
        #expect(StubURLProtocol.requestCount(url) == 1)
        #expect(store.isPanelVisible)
    }

    @Test func pausedLoopFetchesNothingUntilEveryReasonClears() async throws {
        let url = StubGateway.url("store-pause")
        StubURLProtocol.install(for: url) { _ in .json(oneAccountJSON) }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        store.setPaused(.systemSleep, true)
        store.setPaused(.screensAsleep, true)
        store.startAutoRefresh(interval: 0.02)
        try await Task.sleep(for: .milliseconds(150))
        #expect(StubURLProtocol.requestCount(url) == 0)

        store.setPaused(.systemSleep, false)  // screens still asleep
        try await Task.sleep(for: .milliseconds(100))
        #expect(StubURLProtocol.requestCount(url) == 0)

        store.setPaused(.screensAsleep, false)
        for _ in 0..<200 where StubURLProtocol.requestCount(url) < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(StubURLProtocol.requestCount(url) >= 1)
        store.stopAutoRefresh()
    }

    @Test func failuresAreCountedAndASuccessResetsThem() async throws {
        let url = StubGateway.url("store-backoff")
        let phase = Phase()
        StubURLProtocol.install(for: url) { _ in
            if phase.matches(1) { throw URLError(.timedOut) }
            return .json(oneAccountJSON)
        }
        defer { StubURLProtocol.uninstall(url) }

        let store = QuotaStore(source: StubGateway.source(url))
        await store.refresh().value
        await store.refresh().value
        #expect(store.consecutiveFailures == 2)
        phase.set(2)
        await store.refresh().value
        #expect(store.consecutiveFailures == 0)
    }
}

/// Phase switch shared with a stub handler (the stub runs off the main actor).
final class Phase: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 1

    func matches(_ phase: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return value == phase
    }

    func set(_ phase: Int) {
        lock.lock(); defer { lock.unlock() }
        value = phase
    }
}

/// Records the last Authorization header a stub saw.
final class HeaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
