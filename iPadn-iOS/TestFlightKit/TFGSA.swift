import Foundation

/// One diagnostic look at `gsa.apple.com` before the login chain starts.
///
/// It never gates anything: a failed probe is logged, surfaced on the page, and the
/// login still runs. The point is to tell "the network is intercepting Apple's auth
/// host" apart from "the account is limited", which look identical in the login log
/// (both end as `Provisioning HTTP 404`).
public struct TFGSAProbe: Sendable {
    public let host: String
    public let addresses: [String]
    public let fakeIP: String?
    public let status: Int?
    public let bytes: Int
    public let elapsedMS: Int
    public let attempts: Int
    public let failure: String?
    public let controlLine: String
    public let sanityStatus: Int?

    public init(host: String, addresses: [String], fakeIP: String?, status: Int?, bytes: Int,
                elapsedMS: Int, attempts: Int, failure: String?, controlLine: String = "",
                sanityStatus: Int? = nil) {
        self.host = host
        self.addresses = addresses
        self.fakeIP = fakeIP
        self.status = status
        self.bytes = bytes
        self.elapsedMS = elapsedMS
        self.attempts = attempts
        self.failure = failure
        self.controlLine = controlLine
        self.sanityStatus = sanityStatus
    }

    /// Reachability is judged by a plain Apple HTTPS fetch (`sanityURL`), not by
    /// the bare GSA lookup (`GET …/GsService2/lookup` always returns `404 · 0 B`
    /// even on a healthy network), and NOT failed merely because a TUN proxy uses
    /// fake-IP (`198.18.0.0/15`) when Apple HTTPS actually succeeds (`200`).
    public var reachable: Bool {
        if let sanityStatus { return sanityStatus == 200 }
        return false
    }

    public var verdict: String {
        if reachable {
            return fakeIP != nil ? "网络正常（代理 fake-IP 模式）" : "网络正常"
        }
        if fakeIP != nil { return "网络异常（命中代理 fake-IP）" }
        if sanityStatus == nil && status == nil { return "无 HTTP 响应（\(failure ?? "连接失败")）" }
        return "网络异常"
    }

    /// Exactly one line so it reads well in the log next to the login steps.
    public var summary: String {
        let dns = addresses.isEmpty ? "0" : "\(addresses.count)"
        let fake = fakeIP == nil ? "no" : "yes"
        let sanity = sanityStatus.map(String.init) ?? "—"
        let http = status.map(String.init) ?? "—"
        return "gsa: dns=\(dns) fake-ip=\(fake) sanity=\(sanity) gsa-get=\(http) \(elapsedMS)ms attempts=\(attempts) → \(verdict)"
    }

    public var advice: String? {
        reachable ? nil : "Apple 服务连通性异常：疑似代理/VPN 拦截，请关闭手机上的 VPN 或在代理里放行 *.apple.com。"
    }
}

public enum TFGSA {
    public static let url = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!
    static let fakeRange = "198.18.0.0/15"

    /// One request through a chosen session shape. Used to bisect "the network is
    /// fine but our client is wrong" without touching any business logic.
    struct Attempt: Sendable {
        let label: String
        let urlString: String
        let status: Int?
        let bytes: Int
        let headerNames: [String]
        let responseNote: String
        let failure: String?

        var line: String {
            "gsa/\(label): \(urlString) → \(status.map(String.init) ?? "no-http") · \(bytes) B"
                + (responseNote.isEmpty ? "" : " · \(responseNote)")
                + (failure.map { " · \($0)" } ?? "")
                + (headerNames.isEmpty ? "" : " · sent \(headerNames.joined(separator: ","))")
        }
    }

    /// Who answered: Akamai sends `server: AkamaiGHost` plus `x-cache`/`via`, while a
    /// local stub sends almost nothing. This is what separates "Apple said 404" from
    /// "something inside the app answered".
    static func responseNote(_ response: HTTPURLResponse?) -> String {
        guard let response else { return "" }
        var parts: [String] = []
        for key in ["server", "content-type", "content-length", "via", "x-cache", "x-akamai-transformed"] {
            if let value = response.value(forHTTPHeaderField: key) {
                parts.append("\(key)=\(TFRedaction.clean(value))")
            }
        }
        return parts.joined(separator: " ")
    }

    private static func makeProbeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    /// The A/B control the investigation calls for: ephemeral isolated session, a literal
    /// URL, no custom headers, no cookies, no cache.
    static func control() async -> Attempt {
        let session = makeProbeSession()
        defer { session.finishTasksAndInvalidate() }
        return await attempt(label: "control(ephemeral,literal)", session: session, extraHeaders: false)
    }

    /// The real path after the fix: ephemeral isolated session, our headers.
    static func probeRequest() async -> Attempt {
        let session = makeProbeSession()
        defer { session.finishTasksAndInvalidate() }
        return await attempt(label: "probe(ephemeral+headers)", session: session, extraHeaders: true)
    }

    /// Kept as a regression marker only: this is what used to run, and it answers
    /// `404 · 0 B` on this device while the shared session answers `200`.
    static func ephemeralWithHeaders() async -> Attempt {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return await attempt(label: "ephemeral(旧路径)", session: session, extraHeaders: true)
    }

    static func attempt(label: String, session: URLSession, extraHeaders: Bool,
                        url: URL = TFGSA.url) async -> Attempt {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        if extraHeaders {
            request.setValue("application/x-bml+plist", forHTTPHeaderField: "Accept")
            request.setValue(TFConstants.effectiveUserAgent, forHTTPHeaderField: "User-Agent")
        }
        let names = (request.allHTTPHeaderFields ?? [:]).keys.sorted()
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            return Attempt(label: label,
                           urlString: request.url?.absoluteString ?? "nil",
                           status: http?.statusCode,
                           bytes: data.count,
                           headerNames: names,
                           responseNote: responseNote(http),
                           failure: nil)
        } catch {
            return Attempt(label: label,
                           urlString: request.url?.absoluteString ?? "nil",
                           status: nil,
                           bytes: 0,
                           headerNames: names,
                           responseNote: "",
                           failure: TFRedaction.clean((error as NSError).localizedDescription))
        }
    }

    /// Control target that must answer 200 from anywhere with working HTTPS; if this
    /// one passes while GSA 404s, the block is specific to Apple's auth host.
    static let sanityURL = URL(string: "https://www.apple.com/library/test/success.html")!

    static func sanity() async -> Attempt {
        let session = TFNet.session()
        defer { session.finishTasksAndInvalidate() }
        return await attempt(label: "sanity(apple.com)", session: session, extraHeaders: false, url: sanityURL)
    }

    /// Probe Apple HTTPS reachability first (`success.html`). Only fire bare GSA
    /// diagnostic requests when `success.html` fails, avoiding false-positive `404`
    /// noise from Apple's bare-GET rejection on healthy networks.
    public static func probe(log: @escaping @Sendable (String) -> Void) async -> TFGSAProbe {
        do {
            try TFInvariants.check(log: log)
        } catch {
            let message = TFRedaction.clean((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            log("gsa: " + message)
            return TFGSAProbe(
                host: "gsa.apple.com",
                addresses: [],
                fakeIP: nil,
                status: nil,
                bytes: 0,
                elapsedMS: 0,
                attempts: 0,
                failure: message,
                controlLine: "",
                sanityStatus: nil
            )
        }
        let started = Date()
        let addresses = resolve("gsa.apple.com")
        let fake = addresses.first(where: isFakeIP)

        let sanity = await sanity()
        log(sanity.line)

        var controlLine = ""
        var attempts = 1
        var status = sanity.status
        var bytes = sanity.bytes
        var failure = sanity.failure

        if sanity.status != 200 {
            let control = await control()
            controlLine = control.line
            log(control.line)
            let ephemeral = await ephemeralWithHeaders()
            log(ephemeral.line)

            var gsaAttempts = 0
            while gsaAttempts < 2 {
                gsaAttempts += 1
                let result = await probeRequest()
                status = result.status ?? status
                bytes = result.bytes
                failure = result.failure ?? failure
                if result.status != nil { break }
            }
            attempts += gsaAttempts
        }

        let probe = TFGSAProbe(
            host: "gsa.apple.com",
            addresses: addresses,
            fakeIP: fake,
            status: status,
            bytes: bytes,
            elapsedMS: Int(Date().timeIntervalSince(started) * 1000),
            attempts: attempts,
            failure: failure,
            controlLine: controlLine,
            sanityStatus: sanity.status
        )
        log(probe.summary)
        log("gsa: fake-ip=\(fake == nil ? "no" : "yes") (addrs=\(addresses.count))")
        if let advice = probe.advice { log("gsa: \(advice)") }
        return probe
    }

    static func resolve(_ host: String) -> [String] {
        var hints = addrinfo(ai_flags: AI_ADDRCONFIG, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [String] = []
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            if let address = current.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(cString: buffer)
                    if !addresses.contains(text) { addresses.append(text) }
                }
            }
            node = current.pointee.ai_next
        }
        return addresses
    }

    /// True for 198.18.0.0/15 — the benchmarking range proxies use for fake-IP DNS.
    public static func isFakeIP(_ text: String) -> Bool {
        let parts = text.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 198 && (parts[1] == 18 || parts[1] == 19)
    }
}
