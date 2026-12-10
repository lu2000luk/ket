// KetTracing against a mock OTLP endpoint (an injected transport) and the bootstrap settings (21 §6.3). `swift test`.
import XCTest
@testable import KetTracing

final class KetTracingTests: XCTestCase {
    final class Mock: @unchecked Sendable {
        var reqs: [URLRequest] = []
        var status = 200
        var tracing: [String: Any] = ["enabled": true, "sample": 1, "service": "shop-ios", "propagate_origins": ["https://*.api.test"]]
        let lock = NSLock()

        func send(_ r: URLRequest, _ done: @escaping (Int, Data?) -> Void) {
            lock.lock()
            reqs.append(r)
            lock.unlock()
            if r.url!.path == "/f/v1/bootstrap" {
                done(200, try! JSONSerialization.data(withJSONObject: ["tracing": tracing]))
            } else {
                done(status, nil)
            }
        }

        var exports: [URLRequest] { lock.locked { reqs.filter { $0.url!.path == "/otlp/v1/traces" } } }

        func spans() -> [[String: Any]] {
            exports.flatMap { r -> [[String: Any]] in
                let j = try! JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
                let rs = (j["resourceSpans"] as! [[String: Any]])[0]
                return ((rs["scopeSpans"] as! [[String: Any]])[0]["spans"] as! [[String: Any]])
            }
        }
    }

    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        KetTracing.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    func options() -> KetTracing.Options {
        var o = KetTracing.Options(key: "ket_pk_1", host: "https://ket.example.test")
        o.sessionId = "0190a000-0000-7000-8000-00000000abcd"
        o.urlSession = false
        o.queueDir = dir
        o.appVersion = "4.2.0"
        return o
    }

    func start(_ m: Mock, _ o: KetTracing.Options? = nil) -> KetTracing? {
        let e = expectation(description: "settings")
        let t = KetTracing.start(o ?? options(), send: m.send, done: { e.fulfill() })
        wait(for: [e], timeout: 5)
        return t
    }

    func flush(_ t: KetTracing) {
        let e = expectation(description: "flush")
        t.flush { e.fulfill() }
        wait(for: [e], timeout: 5)
    }

    func testSpansReachTheOtlpEndpointWithTheResourceAndTraceparentRules() throws {
        let m = Mock()
        let t = try XCTUnwrap(start(m))
        XCTAssertEqual(m.reqs.first?.value(forHTTPHeaderField: "authorization"), "Bearer ket_pk_1")
        let root = t.startSpan("app_start.cold", part: "app_start")
        let req = URLRequest(url: URL(string: "https://eu.api.test/cart?token=x")!)
        let http = try XCTUnwrap(t.clientSpan(req))
        XCTAssertEqual(t.headers(for: req.url!, span: http)["traceparent"], http.traceparent)
        XCTAssertTrue(t.headers(for: URL(string: "https://other.test/x")!, span: http).isEmpty)
        XCTAssertNil(t.clientSpan(URLRequest(url: URL(string: "https://ket.example.test/i/v1/batch")!)))
        http.end()
        root.end()
        flush(t)
        let names = m.spans().map { $0["name"] as! String }
        XCTAssertEqual(Set(names), ["HTTP GET", "app_start.cold"])
        XCTAssertTrue(m.exports[0].url!.absoluteString.hasSuffix("?k=ket_pk_1"))
        let body = String(decoding: m.exports[0].httpBody!, as: UTF8.self)
        for x in ["sdk:ios", "shop-ios", "4.2.0", "0190a000-0000-7000-8000-00000000abcd"] { XCTAssertTrue(body.contains(x), x) }
    }

    func testOffInTheEnvOrWithoutConsent() {
        let off = Mock()
        off.tracing = ["enabled": false]
        XCTAssertNotNil(start(off))
        XCTAssertNil(KetTracing.shared)

        let denied = Mock()
        var o = options()
        o.consent = { false }
        let t = start(denied, o)!
        t.startSpan("x").end()
        flush(t)
        XCTAssertTrue(denied.exports.isEmpty)
    }

    func testABatchKetCouldNotTakeWaitsOnDiskAndGoesFirstOnTheNextStart() {
        let m = Mock()
        m.status = 503
        let t = start(m)!
        t.startSpan("offline").end()
        flush(t)
        KetTracing.stop()
        m.status = 200
        m.reqs = []
        let t2 = start(m)!
        let e = expectation(description: "stored")
        t2.sendStored { e.fulfill() }
        wait(for: [e], timeout: 5)
        XCTAssertTrue(m.spans().contains { $0["name"] as? String == "offline" })
    }

    func testOriginWildcards() {
        let r = originRegex("https://*.example.com")
        let ok = "https://a.b.example.com", bad = "https://example.com.evil.io"
        XCTAssertNotNil(r.firstMatch(in: ok, range: NSRange(ok.startIndex..., in: ok)))
        XCTAssertNil(r.firstMatch(in: bad, range: NSRange(bad.startIndex..., in: bad)))
    }
}
