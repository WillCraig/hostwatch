import Darwin
import Foundation
import Testing

@testable import HostwatchCore

/// Real adapters, exercised only against loopback and stubs. No Wi-Fi, no external network, no pmset.
@Suite struct SystemAdapterTests {
    /// A listening loopback socket on an ephemeral port.
    final class Listener: @unchecked Sendable {
        let fd: Int32
        let port: UInt16
        init() {
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            listen(sock, 8)
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &bound) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(sock, $0, &len) }
            }
            fd = sock
            port = UInt16(bigEndian: bound.sin_port)
        }
        func close() { Darwin.close(fd) }
    }

    @Test func tcpProbeConnectsToALocalListener() async {
        let l = Listener()
        defer { l.close() }
        let r = await TCPProbe(name: "t", role: .internet, host: "127.0.0.1", port: l.port, timeout: 2).run()
        #expect(r.ok)
        #expect(r.ms != nil)
        #expect(r.detail["connect_ms"] != nil)
    }

    @Test func tcpProbeReportsRefusedWhenNothingListens() async {
        let l = Listener()
        let port = l.port
        l.close()
        let r = await TCPProbe(name: "t", role: .tunnel, host: "127.0.0.1", port: port, timeout: 2).run()
        #expect(!r.ok)
        #expect(r.error == "refused")
        #expect(r.role == .tunnel)
    }

    @Test func dnsProbeResolvesLocalhost() async {
        let r = await DNSProbe(host: "localhost", timeout: 3).run()
        #expect(r.ok)
        #expect(r.role == .dns)
    }

    @Test func tcpProbeWithUnresolvableNameFailsAsDNS() async {
        let r = await TCPProbe(name: "t", role: .internet, host: "host.invalid", port: 9, timeout: 3).run()
        #expect(!r.ok)
        #expect(r.error == "dns_failed" || r.error == "timeout")
    }

    @Test func raceTimeoutGivesUpOnBlockedWork() async {
        let start = Date()
        let v = await raceTimeout(0.1, fallback: "fallback") {
            Thread.sleep(forTimeInterval: 6)
            return "late"
        }
        #expect(v == "fallback")
        // Generous bound: sanitizer builds on shared runners can delay timers by a second or more. Waiting for the
        // blocked work would take 6 s, so this still fails if the timeout is not honoured.
        #expect(Date().timeIntervalSince(start) < 4)
    }

    @Test func httpsProbeClassifiesStubbedResponses() async {
        let session = StubURLProtocol.session()
        StubURLProtocol.box.set { _ in .success((200, Data())) }
        let ok = await HTTPSProbe(name: "h", url: URL(string: "https://example.test")!, session: session).run()
        #expect(ok.ok)
        #expect(ok.detail["status"] == 200)

        StubURLProtocol.box.set { _ in .success((503, Data())) }
        let down = await HTTPSProbe(name: "h", url: URL(string: "https://example.test")!, session: session).run()
        #expect(!down.ok)
        #expect(down.error == "http_503")

        StubURLProtocol.box.set { _ in .failure(URLError(.timedOut)) }
        let slow = await HTTPSProbe(name: "h", url: URL(string: "https://example.test")!, session: session).run()
        #expect(slow.error == "timeout")

        StubURLProtocol.box.set { _ in .failure(URLError(.notConnectedToInternet)) }
        let offline = await HTTPSProbe(name: "h", url: URL(string: "https://example.test")!, session: session).run()
        #expect(offline.error == "offline")
    }

    @Test(arguments: [
        (URLError.Code.timedOut, "timeout"), (.cannotFindHost, "dns_failed"), (.dnsLookupFailed, "dns_failed"),
        (.networkConnectionLost, "connection_lost"), (.cannotConnectToHost, "connect_failed"), (.secureConnectionFailed, "tls_failed"),
    ])
    func urlErrorReasons(_ code: URLError.Code, _ reason: String) {
        #expect(HTTPSProbe.reason(code) == reason)
    }

    @Test func systemCommandRunnerCapturesOutputAndExitStatus() async {
        let runner = SystemCommandRunner()
        let ok = await runner.run("/bin/echo", ["hello"], timeout: 5)
        #expect(ok.ok)
        #expect(ok.stdout == "hello\n")
        let fail = await runner.run("/usr/bin/false", [], timeout: 5)
        #expect(!fail.ok)
        #expect(fail.status == 1)
        let missing = await runner.run("/nonexistent/binary", [], timeout: 5)
        #expect(missing.status == 127)
    }

    @Test func systemCommandRunnerKillsSlowCommandsAndCapsOutput() async {
        let slow = await SystemCommandRunner().run("/bin/sleep", ["30"], timeout: 0.3)
        #expect(slow.timedOut)
        #expect(!slow.ok)
        #expect(slow.durationMs < 5000)
        let big = await SystemCommandRunner(maxBytes: 1000).run("/usr/bin/yes", ["abcdefghij"], timeout: 0.5)
        #expect(big.stdout.count <= 1000)
    }

    @Test func fakeCommandRunnerRecordsCallsAndPrefersLongestPrefix() async {
        let r = FakeCommandRunner(["/bin/x": CommandResult(status: 1), "/bin/x --long": CommandResult(status: 0, stdout: "long")])
        #expect(await r.run("/bin/x", ["--long", "a"], timeout: 1).stdout == "long")
        #expect(await r.run("/bin/x", ["short"], timeout: 1).status == 1)
        #expect(await r.run("/bin/unknown", [], timeout: 1).status == 127)
        #expect(r.calls.count == 3)
    }

    @Test func processInfoSystemReportsPlausibleValues() {
        let s = ProcessInfoSystem()
        #expect(["nominal", "fair", "serious", "critical", "unknown"].contains(s.thermalState))
        _ = s.lowPowerMode
    }

    @Test func nwPathSourceYieldsASnapshotOnTheRealMonitor() async {
        let stream = NWPathSource().updates()
        let first = await withTaskGroup(of: PathSnapshot?.self) { group -> PathSnapshot? in
            group.addTask {
                for await s in stream { return s }; return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000); return nil
            }
            let r = await group.next() ?? nil
            group.cancelAll()
            return r
        }
        #expect(first != nil)
        #expect(["satisfied", "unsatisfied", "requires_connection", "unknown"].contains(first?.status ?? ""))
    }
}

final class StubBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (URLRequest) -> Result<(Int, Data), Error>)?
    func set(_ h: @escaping @Sendable (URLRequest) -> Result<(Int, Data), Error>) { lock.withLock { handler = h } }
    func handle(_ r: URLRequest) -> Result<(Int, Data), Error> { lock.withLock { handler }?(r) ?? .failure(URLError(.unknown)) }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let box = StubBox()
    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: c)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        switch Self.box.handle(request) {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let e):
            client?.urlProtocol(self, didFailWithError: e)
        }
    }
    override func stopLoading() {}
}
