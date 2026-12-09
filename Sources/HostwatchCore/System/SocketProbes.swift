import Darwin
import Foundation

final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    init(_ c: CheckedContinuation<T, Never>) { continuation = c }
    func resume(_ value: T) {
        let c = lock.withLock { () -> CheckedContinuation<T, Never>? in
            let c = continuation
            continuation = nil
            return c
        }
        c?.resume(returning: value)
    }
}

/// Runs blocking work off the cooperative pool and gives up after timeout.
func raceTimeout<T: Sendable>(_ timeout: TimeInterval, fallback: T, work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
        let once = ResumeOnce(cont)
        DispatchQueue.global(qos: .utility).async { once.resume(work()) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { once.resume(fallback) }
    }
}

func milliseconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
}

struct ResolvedAddress: Sendable {
    var family: Int32
    var socktype: Int32
    var proto: Int32
    var address: Data
}

enum SocketOps {
    static func resolve(host: String, port: UInt16?) -> Result<[ResolvedAddress], ResolveFailure> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, port.map { String($0) }, &hints, &res)
        guard rc == 0 else {
            return .failure(ResolveFailure(message: String(cString: gai_strerror(rc))))
        }
        defer { freeaddrinfo(res) }
        var out: [ResolvedAddress] = []
        var p = res
        while let ai = p?.pointee {
            if let addr = ai.ai_addr {
                out.append(
                    ResolvedAddress(
                        family: ai.ai_family, socktype: ai.ai_socktype, proto: ai.ai_protocol,
                        address: Data(bytes: addr, count: Int(ai.ai_addrlen))))
            }
            p = ai.ai_next
        }
        return out.isEmpty ? .failure(ResolveFailure(message: "no addresses")) : .success(out)
    }

    struct ResolveFailure: Error, Sendable { var message: String }

    static func describe(errno e: Int32) -> String {
        switch e {
        case ECONNREFUSED: return "refused"
        case ENETUNREACH: return "network_unreachable"
        case EHOSTUNREACH: return "host_unreachable"
        case ETIMEDOUT: return "timeout"
        case ENETDOWN: return "network_down"
        default: return "errno_\(e)"
        }
    }

    /// nil on success, otherwise a short failure reason.
    static func connectOnce(_ r: ResolvedAddress, deadline: DispatchTime) -> String? {
        let fd = socket(r.family, r.socktype, r.proto)
        guard fd >= 0 else { return "socket_failed" }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let rc = r.address.withUnsafeBytes { raw -> Int32 in
            Darwin.connect(fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(r.address.count))
        }
        if rc == 0 { return nil }
        if errno != EINPROGRESS { return describe(errno: errno) }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let now = DispatchTime.now().uptimeNanoseconds
        let remainingMs = deadline.uptimeNanoseconds > now ? (deadline.uptimeNanoseconds - now) / 1_000_000 : 1
        let pr = poll(&pfd, 1, Int32(min(max(remainingMs, 1), 60_000)))
        if pr == 0 { return "timeout" }
        if pr < 0 { return "poll_failed" }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0 ? nil : describe(errno: err)
    }
}

/// TCP connect with separate DNS and connect timings.
public struct TCPProbe: Probe {
    public let name: String
    public let role: ProbeRole
    public let host: String
    public let port: UInt16
    public let timeout: TimeInterval

    public init(name: String, role: ProbeRole, host: String, port: UInt16, timeout: TimeInterval = 4) {
        self.name = name
        self.role = role
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    public func run() async -> ProbeResult {
        let (name, role, host, port, timeout) = (name, role, host, port, timeout)
        let fallback = ProbeResult(name: name, role: role, ok: false, error: "timeout")
        return await raceTimeout(timeout + 0.5, fallback: fallback) {
            let started = DispatchTime.now()
            let deadline = DispatchTime.now() + timeout
            switch SocketOps.resolve(host: host, port: port) {
            case .failure:
                return ProbeResult(name: name, role: role, ok: false, error: "dns_failed")
            case .success(let addrs):
                let dnsMs = milliseconds(since: started)
                let connectStart = DispatchTime.now()
                var lastError = "connect_failed"
                for a in addrs.prefix(3) {
                    if let e = SocketOps.connectOnce(a, deadline: deadline) {
                        lastError = e
                    } else {
                        let c = milliseconds(since: connectStart)
                        return ProbeResult(
                            name: name, role: role, ok: true, ms: dnsMs + c,
                            detail: ["dns_ms": .number(dnsMs), "connect_ms": .number(c)])
                    }
                }
                return ProbeResult(
                    name: name, role: role, ok: false, error: lastError, detail: ["dns_ms": .number(dnsMs)])
            }
        }
    }
}

/// Times a name lookup through the system resolver.
public struct DNSProbe: Probe {
    public let name: String
    public let role = ProbeRole.dns
    public let host: String
    public let timeout: TimeInterval

    public init(name: String = "dns_lookup", host: String, timeout: TimeInterval = 4) {
        self.name = name
        self.host = host
        self.timeout = timeout
    }

    public func run() async -> ProbeResult {
        let (name, host, timeout) = (name, host, timeout)
        let fallback = ProbeResult(name: name, role: .dns, ok: false, error: "timeout")
        return await raceTimeout(timeout, fallback: fallback) {
            let started = DispatchTime.now()
            switch SocketOps.resolve(host: host, port: nil) {
            case .success: return ProbeResult(name: name, role: .dns, ok: true, ms: milliseconds(since: started))
            case .failure(let f):
                return ProbeResult(
                    name: name, role: .dns, ok: false, error: "dns_failed", detail: ["reason": .string(f.message)])
            }
        }
    }
}

/// HTTPS HEAD. Any HTTP response below 500 counts as reachable.
public struct HTTPSProbe: Probe {
    public let name: String
    public let role = ProbeRole.https
    public let url: URL
    public let timeout: TimeInterval
    private let session: URLSession

    public init(name: String, url: URL, timeout: TimeInterval = 5, session: URLSession? = nil) {
        self.name = name
        self.url = url
        self.timeout = timeout
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public static func reason(_ code: URLError.Code) -> String {
        switch code {
        case .timedOut: return "timeout"
        case .cannotFindHost, .dnsLookupFailed: return "dns_failed"
        case .notConnectedToInternet: return "offline"
        case .networkConnectionLost: return "connection_lost"
        case .cannotConnectToHost: return "connect_failed"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate: return "tls_failed"
        default: return "url_error_\(code.rawValue)"
        }
    }

    public func run() async -> ProbeResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        let started = DispatchTime.now()
        do {
            let (_, response) = try await session.data(for: request)
            let ms = milliseconds(since: started)
            guard let http = response as? HTTPURLResponse else {
                return ProbeResult(name: name, role: role, ok: false, ms: ms, error: "not_http")
            }
            return ProbeResult(
                name: name, role: role, ok: http.statusCode < 500, ms: ms,
                error: http.statusCode < 500 ? nil : "http_\(http.statusCode)",
                detail: ["status": .int(http.statusCode)])
        } catch let e as URLError {
            return ProbeResult(name: name, role: role, ok: false, error: Self.reason(e.code))
        } catch {
            return ProbeResult(name: name, role: role, ok: false, error: "error")
        }
    }
}
