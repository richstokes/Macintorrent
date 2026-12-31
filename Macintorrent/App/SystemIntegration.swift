import AppKit
import ServiceManagement
import UserNotifications

/// Dock badge, notifications, sleep prevention.
final class SystemIntegration {
    private var activity: (any NSObjectProtocol)?
    private var activityPreventsSleep = false
    private var askedForNotifications = false

    func update(network: NetworkState, downloading: Bool, busy: Bool, preferences: Preferences) {
        let badge = preferences.showDockBadge && network.downloadRate > 0 ? Format.rate(network.downloadRate) : nil
        if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }

        // Without an activity App Nap throttles transfers once the window is hidden.
        let preventSleep = downloading && preferences.preventSleep
        if !busy {
            endActivity()
        } else if activity == nil || preventSleep != activityPreventsSleep {
            endActivity()
            activityPreventsSleep = preventSleep
            activity = ProcessInfo.processInfo.beginActivity(
                options: preventSleep ? [.userInitiated, .idleSystemSleepDisabled] : .userInitiatedAllowingIdleSystemSleep,
                reason: "Transferring torrents"
            )
        }
    }

    private func endActivity() {
        activity.map(ProcessInfo.processInfo.endActivity)
        activity = nil
    }

    func requestNotificationPermission() {
        guard !askedForNotifications, !AppDelegate.isTesting else { return }
        askedForNotifications = true
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    func notify(title: String, body: String) {
        guard !AppDelegate.isTesting else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

nonisolated struct NetworkInterface: Identifiable, Hashable, Sendable {
    let name: String
    let addresses: [String]
    var id: String { name }
    var title: String { addresses.isEmpty ? name : "\(name) (\(addresses[0]))" }

    /// Interfaces that are up and have an IPv4 or global IPv6 address.
    static func all() -> [NetworkInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var found: [String: [String]] = [:]
        for entry in sequence(first: head, next: { $0?.pointee.ifa_next }) {
            guard let ifa = entry?.pointee, let address = ifa.ifa_addr, ifa.ifa_flags & UInt32(IFF_UP) != 0,
                  ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            guard !text.hasPrefix("fe80") else { continue }
            if address.pointee.sa_family == UInt8(AF_INET) {
                found[String(cString: ifa.ifa_name), default: []].insert(text, at: 0)
            } else {
                found[String(cString: ifa.ifa_name), default: []].append(text)
            }
        }
        return found.map { NetworkInterface(name: $0, addresses: $1) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}
