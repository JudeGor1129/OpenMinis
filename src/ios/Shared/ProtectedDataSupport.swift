import Foundation
import UIKit
import SwiftUI

/// Paths shared by the network and shell subsystems. Resolve through Minis'
/// explicit container locator so the no-sandbox toolchain entitlement does not
/// redirect state into a different container.
enum AppDirectories {
    static var documents: URL { ContainerLocator.documentsDirectory }
    static var library: URL { ContainerLocator.libraryDirectory }
    static var applicationSupport: URL { ContainerLocator.applicationSupportDirectory }
    static var caches: URL { ContainerLocator.cachesDirectory }
    static var home: String { ContainerLocator.dataContainer?.path ?? NSHomeDirectory() }
}

enum AppLifecycle {
    static let didBecomeActive = UIApplication.didBecomeActiveNotification
    static let willResignActive = UIApplication.willResignActiveNotification
    static let didEnterBackground = UIApplication.didEnterBackgroundNotification
    static let willEnterForeground = UIApplication.willEnterForegroundNotification
    static let willTerminate = UIApplication.willTerminateNotification
    static let didReceiveMemoryWarning = UIApplication.didReceiveMemoryWarningNotification
    static let protectedDataDidBecomeAvailable = UIApplication.protectedDataDidBecomeAvailableNotification
    static let protectedDataWillBecomeUnavailable = UIApplication.protectedDataWillBecomeUnavailableNotification
    static var isActive: Bool { UIApplication.shared.applicationState == .active }
    static var isInBackground: Bool { UIApplication.shared.applicationState == .background }
    // Tailscale node keys use complete protection (class A), unlike the
    // class-C network settings gate which stays open after first unlock.
    static var isProtectedDataAvailable: Bool { UIApplication.shared.isProtectedDataAvailable }
    static var stateName: String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }
}

enum ProtectedRead<Value> {
    case value(Value)
    case missing
    case unreadable(String)
    case corrupt(String)

    func map<T>(_ transform: (Value) throws -> T) -> ProtectedRead<T> {
        switch self {
        case .value(let value):
            do { return .value(try transform(value)) }
            catch { return .corrupt(String(describing: error)) }
        case .missing: return .missing
        case .unreadable(let why): return .unreadable(why)
        case .corrupt(let why): return .corrupt(why)
        }
    }
}

enum ProtectedFile {
    static func read(_ url: URL,
                     exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                     read: (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ProtectedRead<Data> {
        // Do not treat fileExists(false) as proof of absence: Foundation may
        // return false when a parent is inaccessible (for example EACCES).
        // Read directly and classify only explicit ENOENT as missing.
        _ = exists
        do { return .value(try read(url)) }
        catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return .missing }
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return .missing }
            return .unreadable("\(ns.domain) \(ns.code)")
        }
    }

    static func decode<T: Decodable>(_ type: T.Type, from url: URL,
                                     decoder: JSONDecoder = JSONDecoder()) -> ProtectedRead<T> {
        read(url).map { try decoder.decode(type, from: $0) }
    }
}

enum ProtectedLoadDecision<Value> {
    case use(Value)
    case startEmpty
    case setAsideCorrupt(String)
    case wait(String)

    var isWaiting: Bool { if case .wait = self { return true }; return false }

    static func decide(_ read: ProtectedRead<Value>, protectedDataAvailable: Bool) -> ProtectedLoadDecision<Value> {
        switch read {
        case .value(let value): return .use(value)
        case .missing: return protectedDataAvailable ? .startEmpty : .wait("protected data unavailable")
        case .corrupt(let why): return protectedDataAvailable ? .setAsideCorrupt(why) : .wait(why)
        case .unreadable(let why): return .wait(why)
        }
    }
}

/// First-unlock (class C) gate. It stays open after the first unlock because
/// UntilFirstUserAuthentication data remains readable while the device locks.
enum ProtectedDataGate {
    private static let lock = NSLock()
    private static var opened = false
    private static var callbacks: [@MainActor () -> Void] = []
    private static var observers: [NSObjectProtocol] = []
    private static let sentinel = ContainerLocator.libraryDirectory.appendingPathComponent(".protected-data-probe")

    private static var started = false
    static let didOpen = Notification.Name("MinisProtectedDataGateDidOpen")
    static var isAvailable: Bool {
        lock.lock(); let ready = opened; lock.unlock()
        return ready || probe()
    }

    static func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        for name in [AppLifecycle.protectedDataDidBecomeAvailable, AppLifecycle.didBecomeActive] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in openIfAvailable() })
        }
        lock.lock(); observers = tokens; lock.unlock()
        // Covers an unlock between observer registration and the first probe.
        openIfAvailable()
    }

    static func whenAvailable(_ label: String, _ body: @escaping @MainActor () -> Void) {
        start()
        lock.lock(); callbacks.append(body); lock.unlock()
        // One drain path for old AND newly registered callbacks. Never mark
        // the gate open while leaving earlier callbacks stranded forever.
        openIfAvailable()
    }

    static func sentinelReadable() -> Bool { probe() }

    private static func openIfAvailable() {
        guard isAvailable else { return }
        lock.lock()
        let firstOpen = !opened
        opened = true
        let pending = callbacks
        callbacks.removeAll()
        lock.unlock()
        for callback in pending { Task { @MainActor in callback() } }
        if firstOpen {
            DispatchQueue.main.async { NotificationCenter.default.post(name: didOpen, object: nil) }
        }
    }

    private static func probe() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: sentinel.path) { return (try? Data(contentsOf: sentinel)) != nil }
        do {
            try fm.createDirectory(at: sentinel.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: sentinel, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }
}

struct ProtectedDataWaitingNotice: View {
    var body: some View {
        Section {
            Label("Waiting for the device to be unlocked", systemImage: "lock.shield")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }
}
