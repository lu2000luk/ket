import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(UIKit)
import UIKit
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif

extension NSLock {
    func locked<T>(_ f: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try f()
    }
}

/// URLSession client spans (21 §6.3): registered for `URLSession.shared`; add it to a custom configuration with
/// `KetTracing.instrument(_:)`. Requests carry `traceparent` for the allowed origins only.
public final class KetURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handled = "dev.ket.handled"
    private var task: URLSessionDataTask?
    private var span: KetSpan?
    private static let inner = URLSession(configuration: .default)

    override public class func canInit(with request: URLRequest) -> Bool {
        guard let t = KetTracing.shared, let url = request.url, ["http", "https"].contains(url.scheme ?? "") else { return false }
        return property(forKey: handled, in: request) == nil && !t.isOwn(url)
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: Self.handled, in: mutable)
        var req = mutable as URLRequest
        if let t = KetTracing.shared, let s = t.clientSpan(req), let url = req.url {
            span = s
            for (k, v) in t.headers(for: url, span: s) { req.setValue(v, forHTTPHeaderField: k) }
        }
        task = Self.inner.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            self.span?.setAttribute("http.response.status_code", status)
            if status == 0 || status >= 500 { self.span?.fail() }
            self.span?.end()
            if let response { self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            if let data { self.client?.urlProtocol(self, didLoad: data) }
            if let error { self.client?.urlProtocol(self, didFailWithError: error) } else { self.client?.urlProtocolDidFinishLoading(self) }
        }
        task?.resume()
    }

    override public func stopLoading() { task?.cancel() }
}

extension KetTracing {
    /// Adds the client spans to a custom URLSession configuration.
    public static func instrument(_ c: URLSessionConfiguration) {
        c.protocolClasses = [KetURLProtocol.self] + (c.protocolClasses ?? [])
    }

    func installIntegrations() {
        if o.urlSession { URLProtocol.registerClass(KetURLProtocol.self) }
        #if canImport(UIKit) && !os(watchOS)
        DispatchQueue.main.async { KetUIKit.install(self) }
        #endif
    }

    func uninstallIntegrations() {
        URLProtocol.unregisterClass(KetURLProtocol.self)
    }
}

#if canImport(UIKit) && !os(watchOS)
/// App start (process start to the first active state), view controller loads (`viewDidLoad` to `viewDidAppear`) and
/// slow (> 16 ms) and frozen (> 700 ms) frames per screen visit (21 §6.3).
enum KetUIKit {
    static var installed = false
    static var appStart: KetSpan?
    static var loads = NSMapTable<UIViewController, KetSpan>.weakToStrongObjects()
    static var link: CADisplayLink?
    static var last: CFTimeInterval = 0
    static var frames = (total: 0, slow: 0, frozen: 0)
    static var visit: (UIViewController, Date)?

    static func install(_ t: KetTracing) {
        guard !installed else { return }
        installed = true
        if let started = processStart(), Date().timeIntervalSince(started) < 60 {
            appStart = t.startSpan("app_start.cold", attrs: ["app_start.type": "cold"], root: true, start: started, part: "app_start")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            appStart?.end()
            appStart = nil
        }
        if UIApplication.shared.applicationState == .active { appStart?.end(); appStart = nil }
        swizzle(#selector(UIViewController.viewDidLoad), #selector(UIViewController.ket_viewDidLoad))
        swizzle(#selector(UIViewController.viewDidAppear(_:)), #selector(UIViewController.ket_viewDidAppear(_:)))
        swizzle(#selector(UIViewController.viewWillDisappear(_:)), #selector(UIViewController.ket_viewWillDisappear(_:)))
        let l = CADisplayLink(target: Ticker.shared, selector: #selector(Ticker.tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    static func swizzle(_ a: Selector, _ b: Selector) {
        guard let m1 = class_getInstanceMethod(UIViewController.self, a), let m2 = class_getInstanceMethod(UIViewController.self, b) else { return }
        method_exchangeImplementations(m1, m2)
    }

    static func processStart() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000)
    }

    final class Ticker: NSObject {
        static let shared = Ticker()
        @objc func tick(_ l: CADisplayLink) {
            defer { last = l.timestamp }
            guard last > 0, visit != nil else { return }
            let d = l.timestamp - last
            frames.total += 1
            if d > 0.7 { frames.frozen += 1 } else if d > 0.0167 * 1.5 { frames.slow += 1 }
        }
    }
}

extension UIViewController {
    @objc func ket_viewDidLoad() {
        ket_viewDidLoad()
        guard let t = KetTracing.shared, t.part("screens") else { return }
        KetUIKit.loads.setObject(t.startSpan("screen_load", attrs: ["screen.name": String(describing: type(of: self)), "screen.type": "view_controller"], parent: KetUIKit.appStart, part: "screens"), forKey: self)
    }

    @objc func ket_viewDidAppear(_ animated: Bool) {
        ket_viewDidAppear(animated)
        KetUIKit.loads.object(forKey: self)?.end()
        KetUIKit.loads.removeObject(forKey: self)
        if parent == nil || parent is UINavigationController || parent is UITabBarController {
            KetUIKit.visit = (self, Date())
            KetUIKit.frames = (0, 0, 0)
        }
    }

    @objc func ket_viewWillDisappear(_ animated: Bool) {
        ket_viewWillDisappear(animated)
        guard let (vc, from) = KetUIKit.visit, vc === self, let t = KetTracing.shared else { return }
        KetUIKit.visit = nil
        let f = KetUIKit.frames
        if f.total > 0 {
            t.startSpan("frames", attrs: ["screen.name": String(describing: type(of: self)), "frames.total": f.total, "frames.slow": f.slow, "frames.frozen": f.frozen], root: true, start: from, part: "frames").end()
        }
    }
}
#endif

#if canImport(SwiftUI)
@available(iOS 13.0, macOS 10.15, tvOS 13.0, *)
struct KetTraced: ViewModifier {
    let name: String

    func body(content: Content) -> some View {
        content
            .onAppear {
                let s = KetTracing.shared?.startSpan("screen_load", attrs: ["screen.name": name, "screen.type": "swiftui"], root: true, part: "screens")
                // the next main-queue turn: the first render of the screen is done
                DispatchQueue.main.async { s?.end() }
            }
    }
}

@available(iOS 13.0, macOS 10.15, tvOS 13.0, *)
extension View {
    /// A `screen_load` span for this SwiftUI screen (21 §6.3).
    public func ketTraced(_ name: String) -> some View { modifier(KetTraced(name: name)) }
}
#endif
