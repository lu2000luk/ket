import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A span of `KetTracing`; `end()` records it. Thread-safe.
public final class KetSpan: @unchecked Sendable {
    public let traceId: String
    public let spanId: String
    let parentId: String?
    let name: String
    let kind: Int
    let start: Date
    let part: String?
    private let lock = NSLock()
    private(set) var attrs: [String: Any] = [:]
    private(set) var events: [(String, Date, [String: Any])] = []
    private(set) var end: Date?
    private(set) var error = false
    weak var tracer: KetTracing?

    init(tracer: KetTracing, name: String, parent: KetSpan?, kind: Int, start: Date, part: String?, attrs: [String: Any]) {
        self.tracer = tracer
        traceId = parent?.traceId ?? randomHex(16)
        spanId = randomHex(8)
        parentId = parent?.spanId
        self.name = name
        self.kind = kind
        self.start = start
        self.part = part
        self.attrs = attrs
    }

    public func setAttribute(_ key: String, _ value: Any) { lock.locked { attrs[key] = value } }
    public func addEvent(_ name: String, _ attrs: [String: Any] = [:]) { lock.locked { events.append((name, Date(), attrs)) } }
    public func fail() { lock.locked { error = true } }
    public var traceparent: String { "00-\(traceId)-\(spanId)-01" }

    public func end(at: Date = Date()) {
        let first: Bool = lock.locked {
            if end != nil { return false }
            end = at
            return true
        }
        if first { tracer?.record(self) }
    }

    func snapshot() -> (attrs: [String: Any], events: [(String, Date, [String: Any])], end: Date, error: Bool) {
        lock.locked { (attrs, events, end ?? start, error) }
    }
}

func randomHex(_ bytes: Int) -> String {
    var s: String
    repeat {
        s = (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    } while s.allSatisfy { $0 == "0" }
    return s
}

/// Zero-config tracing (21 §6.3): settings from `GET /f/v1/bootstrap` with the publishable key; spans to the OTLP
/// receiver as OTLP/HTTP JSON (`ket.source=sdk:ios`); a batch Ket could not take waits in a file in Caches and goes
/// first on the next start (the 02 §4.13 retry rules). Nothing is recorded while `consent` answers false.
public final class KetTracing: @unchecked Sendable {
    /// The running instance (`KetTracing.start`); the integrations use it.
    public private(set) static var shared: KetTracing?

    public struct Options {
        public var key: String
        public var host: String
        public var sessionId: String?
        public var service: String?
        public var appVersion: String?
        public var environment: String?
        public var consent: (() -> Bool)?
        /// URLSession client spans through `KetURLProtocol` on `URLSession.shared` (opt-out).
        public var urlSession = true
        public var tracing = true
        public var queueDir: URL?

        public init(key: String, host: String) {
            self.key = key
            self.host = host
        }
    }

    /// `HTTP` transport: (request) -> status, 0 for a network error. Injectable for tests.
    public typealias Send = (URLRequest, @escaping (Int, Data?) -> Void) -> Void

    let o: Options
    let host: String
    let session: String
    private let send: Send
    private let lock = NSLock()
    private var settings: [String: Any]?
    private var on = true
    private var sampled = true
    private var origins: [NSRegularExpression] = []
    private var buf: [KetSpan] = []
    private var timer: DispatchWorkItem?
    private var attempt = 0
    private let queue: URL
    private let q = DispatchQueue(label: "dev.ket.tracing")

    static let maxSpans = 300, flushAt = 50, flushEvery = 5.0, maxStored = 20
    static let version = "0.1.0"

    init(_ o: Options, send: Send?) {
        self.o = o
        host = o.host.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        session = o.sessionId ?? UUID().uuidString.lowercased()
        let raw = URLSession(configuration: .ephemeral)
        self.send = send ?? { req, done in
            raw.dataTask(with: req) { d, r, _ in done((r as? HTTPURLResponse)?.statusCode ?? 0, d) }.resume()
        }
        let dir = o.queueDir ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        queue = dir.appendingPathComponent("ket-traces-\(abs(o.key.hashValue)).json")
        origins = [originRegex(origin(host))]
    }

    /// Starts tracing (once per process). `boot` is the bootstrap's `tracing` object when the app already has it.
    @discardableResult
    public static func start(_ o: Options, boot: [String: Any]? = nil, send: Send? = nil, done: (() -> Void)? = nil) -> KetTracing? {
        guard o.tracing, shared == nil else { return shared }
        let t = KetTracing(o, send: send)
        shared = t
        t.installIntegrations()
        if let boot {
            t.apply(boot)
            done?()
        } else {
            t.fetchSettings { t.apply($0); done?() }
        }
        return t
    }

    /// Stops tracing and removes the integrations.
    public static func stop() {
        shared?.uninstallIntegrations()
        shared = nil
    }

    private func fetchSettings(_ cb: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: "\(host)/f/v1/bootstrap") else { return cb(nil) }
        var r = URLRequest(url: url)
        r.setValue("Bearer \(o.key)", forHTTPHeaderField: "authorization")
        send(r) { status, data in
            let j = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            cb(status == 200 ? j?["tracing"] as? [String: Any] : nil)
        }
    }

    func apply(_ t: [String: Any]?) {
        guard let t, t["enabled"] as? Bool == true else {
            lock.locked {
                on = false
                buf = []
            }
            KetTracing.stop()
            return
        }
        let sample = (t["sample"] as? NSNumber)?.doubleValue ?? 1
        let tail = session.replacingOccurrences(of: "-", with: "").suffix(8)
        let extra = (t["propagate_origins"] as? [String] ?? []).filter { $0 != "self" }
        lock.locked {
            sampled = Double(UInt64(tail, radix: 16) ?? 0) / 4294967296 < sample
            origins = ([origin(host)] + extra).map(originRegex)
            settings = t
        }
        q.async { self.sendStored() }
        flush()
    }

    public var isRecording: Bool { lock.locked { on && sampled } && (o.consent?() ?? true) }

    func part(_ p: String?) -> Bool {
        guard let p else { return true }
        return lock.locked { on && ((settings?["mobile"] as? [String: Any])?[p] as? Bool) != false }
    }

    /// The span new spans are children of (set by `withSpan`), per thread.
    public var active: KetSpan? {
        get { Thread.current.threadDictionary["dev.ket.span"] as? KetSpan }
        set { Thread.current.threadDictionary["dev.ket.span"] = newValue }
    }

    public func startSpan(_ name: String, attrs: [String: Any] = [:], parent: KetSpan? = nil, root: Bool = false, kind: Int = 1, start: Date = Date(), part: String? = nil) -> KetSpan {
        KetSpan(tracer: self, name: name, parent: root ? nil : (parent ?? active), kind: kind, start: start, part: part, attrs: attrs)
    }

    public func withSpan<T>(_ name: String, attrs: [String: Any] = [:], _ body: (KetSpan) throws -> T) rethrows -> T {
        let s = startSpan(name, attrs: attrs)
        let prev = active
        active = s
        defer {
            active = prev
            s.end()
        }
        do { return try body(s) } catch {
            s.fail()
            throw error
        }
    }

    /// `traceparent` for Ket's host and the env's `propagate_origins` only.
    public func headers(for url: URL, span: KetSpan) -> [String: String] {
        let o = origin(url.absoluteString)
        let ok = lock.locked { origins.contains { $0.firstMatch(in: o, range: NSRange(o.startIndex..., in: o)) != nil } }
        return !o.isEmpty && ok ? ["traceparent": span.traceparent] : [:]
    }

    /// Ket's ingest, trace and bootstrap endpoints are never traced.
    public func isOwn(_ url: URL) -> Bool {
        let s = url.absoluteString
        return s.hasPrefix(host) && (s.contains("/i/v1/") || s.contains("/otlp/v1/") || s.contains("/f/v1/bootstrap"))
    }

    /// A client span for `request`, or nil when it is not traced.
    public func clientSpan(_ request: URLRequest) -> KetSpan? {
        guard let url = request.url, !isOwn(url), part("http"), lock.locked({ settings == nil }) || isRecording else { return nil }
        let m = request.httpMethod ?? "GET"
        return startSpan("HTTP \(m)", attrs: ["http.request.method": m, "url.full": url.absoluteString.components(separatedBy: "?")[0]], kind: 3, part: "http")
    }

    func record(_ s: KetSpan) {
        if o.consent?() == false { return }
        let n: Int? = lock.locked {
            if !on || (settings != nil && !sampled) { return nil }
            if buf.count >= Self.maxSpans { buf.removeFirst() }
            buf.append(s)
            if timer == nil {
                let w = DispatchWorkItem { [weak self] in self?.flush() }
                timer = w
                q.asyncAfter(deadline: .now() + Self.flushEvery, execute: w)
            }
            return buf.count
        }
        if let n, n >= Self.flushAt { flush() }
    }

    /// Sends the recorded spans now (once the env's settings are in). `done` runs after the attempt.
    public func flush(done: (() -> Void)? = nil) {
        q.async {
            let spans: [KetSpan] = self.lock.locked {
                self.timer?.cancel()
                self.timer = nil
                guard self.settings != nil, self.sampled else { return [] }
                let out = self.buf
                self.buf = []
                return out
            }.filter { self.part($0.part) }
            guard !spans.isEmpty, let body = self.body(spans) else { done?(); return }
            self.post(body) { ok in
                if !ok { self.store(body) }
                done?()
            }
        }
    }

    private func post(_ body: Data, _ cb: @escaping (Bool) -> Void) {
        let k = o.key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? o.key
        guard let url = URL(string: "\(host)/otlp/v1/traces?k=\(k)") else { return cb(true) }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.httpBody = body
        send(r) { status, _ in
            self.q.async {
                if (200..<300).contains(status) || ((400..<500).contains(status) && status != 408 && status != 429) {
                    self.attempt = 0
                    return cb(true)
                }
                let delay = min(300.0, pow(2.0, Double(min(self.attempt, 8))))
                self.attempt += 1
                self.q.asyncAfter(deadline: .now() + delay * Double.random(in: 0.5...1)) { self.sendStored() }
                cb(false)
            }
        }
    }

    private func stored() -> [String] {
        guard let d = try? Data(contentsOf: queue) else { return [] }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String] ?? []
    }

    func store(_ body: Data) {
        var l = stored()
        l.append(String(decoding: body, as: UTF8.self))
        if l.count > Self.maxStored { l.removeFirst(l.count - Self.maxStored) }
        try? JSONSerialization.data(withJSONObject: l).write(to: queue, options: .atomic)
    }

    func sendStored(done: (() -> Void)? = nil) {
        let l = stored()
        guard !l.isEmpty else { done?(); return }
        try? FileManager.default.removeItem(at: queue)
        func next(_ n: Int) {
            guard n < l.count else { done?(); return }
            post(Data(l[n].utf8)) { ok in
                if ok { return next(n + 1) }
                for rest in l[n...] { self.store(Data(rest.utf8)) }
                done?()
            }
        }
        next(0)
    }

    private func kv(_ m: [String: Any?]) -> [[String: Any]] {
        m.compactMap { k, v in
            guard let v else { return nil }
            let value: [String: Any]
            switch v {
            case let b as Bool: value = ["boolValue": b]
            case let i as Int: value = ["intValue": String(i)]
            case let d as Double: value = ["doubleValue": d]
            default: value = ["stringValue": "\(v)"]
            }
            return ["key": k, "value": value]
        }.sorted { ($0["key"] as! String) < ($1["key"] as! String) }
    }

    private func nanos(_ d: Date) -> String { String(UInt64(d.timeIntervalSince1970 * 1000)) + "000000" }

    func body(_ spans: [KetSpan]) -> Data? {
        let resource: [String: Any?] = [
            "service.name": o.service ?? lock.locked { settings?["service"] as? String } ?? Bundle.main.bundleIdentifier ?? "ios-app",
            "service.version": o.appVersion ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            "deployment.environment.name": o.environment,
            "telemetry.sdk.name": "KetTracing",
            "telemetry.sdk.language": "swift",
            "telemetry.sdk.version": Self.version,
            "ket.source": "sdk:ios",
            "session.id": session,
            "os.name": ProcessInfo.processInfo.operatingSystemVersionString,
        ]
        let out: [[String: Any]] = spans.map { s in
            let x = s.snapshot()
            var m: [String: Any] = [
                "traceId": s.traceId, "spanId": s.spanId, "name": s.name, "kind": s.kind,
                "startTimeUnixNano": nanos(s.start), "endTimeUnixNano": nanos(x.end),
                "attributes": kv(x.attrs),
                "events": x.events.map { ["name": $0.0, "timeUnixNano": nanos($0.1), "attributes": kv($0.2)] },
            ]
            if let p = s.parentId { m["parentSpanId"] = p }
            if x.error { m["status"] = ["code": 2] }
            return m
        }
        let doc: [String: Any] = ["resourceSpans": [[
            "resource": ["attributes": kv(resource)],
            "scopeSpans": [["scope": ["name": "KetTracing", "version": Self.version], "spans": out]],
        ]]]
        return try? JSONSerialization.data(withJSONObject: doc)
    }
}

func origin(_ url: String) -> String {
    guard let c = URLComponents(string: url), let s = c.scheme, let h = c.host, !h.isEmpty else { return "" }
    return "\(s)://\(h)\(c.port.map { ":\($0)" } ?? "")".lowercased()
}

// `https://*.example.com` matches any subdomain (21 §6.1)
func originRegex(_ o: String) -> NSRegularExpression {
    let p = o.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        .components(separatedBy: "*.").map(NSRegularExpression.escapedPattern(for:)).joined(separator: "(?:[a-z0-9-]+\\.)+")
    return (try? NSRegularExpression(pattern: "^\(p)$")) ?? NSRegularExpression()
}
