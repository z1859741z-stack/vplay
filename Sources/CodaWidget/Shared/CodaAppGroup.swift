import Foundation

// Compiled into BOTH the app target (CodaIOS) and the widget extension
// (CodaWidget), so both sides pick the App Group by exactly the same rules.
//
// The group is never hardcoded to one signer: re-signing tools (全能签 etc.)
// replace the bundle id and write entitlements from the installer's own
// provisioning profile, so a literal `group.wow.caicai.coda` stops existing.
// Instead:
//   1. "group." + <app bundle id>         (app: own id; widget: parent .app's id)
//   2. groups listed in embedded.mobileprovision (own bundle, then parent app)
//   3. legacy "group.wow.caicai.coda"
// The first one the system actually grants (containerURL non-nil and writable)
// wins. The result is cached for the life of the process.

enum CodaAppGroup {
    static let legacyIdentifier = "group.wow.caicai.coda"

    struct Resolution {
        let appBundleID: String
        let candidates: [String]
        /// Every candidate the system grants, in candidate order.
        let accessible: [(id: String, container: URL)]

        var identifier: String? { accessible.first?.id }
        var container: URL? { accessible.first?.container }
    }

    /// Resolved once per process (Swift statics are lazily, thread-safely initialised).
    static let resolution: Resolution = resolve()

    static var identifier: String? { resolution.identifier }
    static var containerURL: URL? { resolution.container }
    static var appBundleID: String { resolution.appBundleID }

    /// Shared UserDefaults for the resolved group (nil when no group is granted).
    static var defaults: UserDefaults? {
        identifier.flatMap { UserDefaults(suiteName: $0) }
    }

    /// One-line diagnostic: the group in use, or why there is none.
    static var diagnostic: String {
        if let identifier { return identifier }
        return "无共享组 \(appBundleID)"
    }

    // MARK: - Resolution

    private static func resolve() -> Resolution {
        let main = Bundle.main
        let parentApp = parentAppURL(of: main.bundleURL)
        let appID = currentAppBundleID(bundle: main, parentApp: parentApp)

        var candidates: [String] = []
        func add(_ id: String?) {
            guard let id, !id.isEmpty, !candidates.contains(id) else { return }
            candidates.append(id)
        }
        if !appID.isEmpty { add("group." + appID) }
        provisionedGroups(in: main.bundleURL).forEach { add($0) }
        if let parentApp { provisionedGroups(in: parentApp).forEach { add($0) } }
        add(legacyIdentifier)

        var accessible: [(id: String, container: URL)] = []
        for id in candidates {
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id),
                  isUsable(url) else { continue }
            accessible.append((id, url))
        }
        return Resolution(appBundleID: appID, candidates: candidates, accessible: accessible)
    }

    /// For an .appex at X.app/PlugIns/Y.appex, returns X.app.
    private static func parentAppURL(of bundleURL: URL) -> URL? {
        guard bundleURL.pathExtension == "appex" else { return nil }
        let app = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    private static func currentAppBundleID(bundle: Bundle, parentApp: URL?) -> String {
        let own = bundle.bundleIdentifier ?? ""
        guard bundle.bundleURL.pathExtension == "appex" else { return own }
        // Prefer the containing app's real Info.plist: robust if the re-signer
        // renames the extension's id in an unexpected way.
        if let parentApp,
           let info = NSDictionary(contentsOf: parentApp.appendingPathComponent("Info.plist")),
           let id = info["CFBundleIdentifier"] as? String, !id.isEmpty {
            return id
        }
        // Fallback: strip the last dot component (wow.caicai.coda.widget → wow.caicai.coda).
        if let dot = own.lastIndex(of: ".") { return String(own[..<dot]) }
        return own
    }

    /// App groups granted by the bundle's embedded provisioning profile, if any.
    static func provisionedGroups(in bundleURL: URL) -> [String] {
        let url = bundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return [] }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups.filter { !$0.contains("*") }
    }

    private static func isUsable(_ container: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: container.path) { return true }
        do {
            try fm.createDirectory(at: container, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }
}
