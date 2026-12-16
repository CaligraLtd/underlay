// Runtime white-label configuration loaded from Contents/Resources/brand.json
// (or UNDERLAY_BRAND_JSON for testing). When no file is present, every field
// resolves to Underlay's own defaults.
import Foundation

struct BrandConfig: Codable, Equatable {
    struct ThemeOverrides: Codable, Equatable {
        var ink: String?
        var side: String?
        var surface: String?
        var raised: String?
        var line: String?
        var edge: String?
        var text: String?
        var text2: String?
        var text3: String?
        var accent: String?
        var primary: String?
        var onAccent: String?
        var accentSoft: String?
        var accentLine: String?
        var green: String?
        var red: String?
        var redSoft: String?
    }

    struct RemoteImageConfig: Codable, Equatable {
        /// HTTPS URL serving a JSON manifest describing the compressed disk image.
        var manifestURL: String
        /// Identifier written into `Machine.distro` (also used for `distros/<id>.svg`).
        var distroId: String?
        /// Display name for the OS shown in the UI (for example, "Fedora").
        var distroTitle: String?
        /// When true, the guest handles its own first-boot account setup and boots directly in front.
        var skipFirstBootAccount: Bool?

        var resolvedDistroId: String { distroId ?? "remote" }
        var resolvedDistroTitle: String { distroTitle ?? BrandConfig.current.resolvedDefaultMachineName }
        var skipsFirstBoot: Bool { skipFirstBootAccount ?? true }
    }

    struct BootSplashConfig: Codable, Equatable {
        /// Resource path relative to `Contents/Resources` (for example, "boot-logo.svg").
        var logo: String
        /// Rendered width in points; height follows the image's aspect ratio. Default: 80.
        var width: Double?
        /// Background hex colour (for example, "#000000"). Default: "#000000".
        var background: String?

        var resolvedWidth: CGFloat {
            if let width, width > 0 { return CGFloat(width) }
            return 80
        }

        var resolvedBackgroundHex: UInt32 {
            guard let background else { return 0x000000 }
            let clean = background.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "#", with: "")
                .replacingOccurrences(of: "0x", with: "")
            guard clean.count == 6, let v = UInt32(clean, radix: 16) else { return 0x000000 }
            return v
        }
    }

    var appName: String?
    var supportDir: String?
    var logDir: String?
    var socketPrefix: String?
    var defaultMachineName: String?
    var defaultDiskGiB: Int?
    var commandLinkPath: String?
    var launchDirectly: Bool?
    var guestLabel: String?
    var remoteImage: RemoteImageConfig?
    var bootSplash: BootSplashConfig?
    var theme: ThemeOverrides?

    /// Directory containing the loaded `brand.json`, used to resolve relative resource paths.
    var baseURL: URL?

    private enum CodingKeys: String, CodingKey {
        case appName, supportDir, logDir, socketPrefix, defaultMachineName, defaultDiskGiB
        case commandLinkPath, launchDirectly, guestLabel, remoteImage, bootSplash, theme
    }

    static let current: BrandConfig = load()

    static func load(from url: URL? = nil) -> BrandConfig {
        let candidate: URL? = url
            ?? ProcessInfo.processInfo.environment["UNDERLAY_BRAND_JSON"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.url(forResource: "brand", withExtension: "json")
        guard let candidate, let data = try? Data(contentsOf: candidate) else { return BrandConfig() }
        do {
            var config = try JSONDecoder().decode(BrandConfig.self, from: data)
            config.baseURL = candidate.deletingLastPathComponent()
            return config
        } catch {
            NSLog("Underlay: failed to decode %@: %@", candidate.path, error.localizedDescription)
            return BrandConfig()
        }
    }

    func resolveResource(_ relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            let url = URL(fileURLWithPath: trimmed)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        if let baseURL {
            let url = baseURL.appendingPathComponent(trimmed)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        if let res = Bundle.main.resourceURL {
            let url = res.appendingPathComponent(trimmed)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    var resolvedAppName: String {
        if let appName, !appName.isEmpty { return appName }
        if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return "Underlay"
    }

    var resolvedSupportDir: String {
        if let supportDir, !supportDir.isEmpty { return supportDir }
        return "Underlay"
    }

    var resolvedLogDir: String {
        if let logDir, !logDir.isEmpty { return logDir }
        return resolvedSupportDir
    }

    var resolvedSocketPrefix: String {
        if let socketPrefix, !socketPrefix.isEmpty { return socketPrefix }
        return "underlay"
    }

    var resolvedDefaultMachineName: String {
        if let defaultMachineName, !defaultMachineName.isEmpty { return defaultMachineName }
        return "Linux"
    }

    var resolvedDefaultDiskGiB: Int {
        if let defaultDiskGiB, defaultDiskGiB > 0 { return defaultDiskGiB }
        return 128
    }

    var resolvedCommandLinkPath: String {
        if let commandLinkPath, !commandLinkPath.isEmpty { return commandLinkPath }
        return "/usr/local/bin/underlay"
    }

    var resolvedGuestLabel: String {
        if let guestLabel, !guestLabel.isEmpty { return guestLabel }
        return "Linux"
    }

    var launchesDirectly: Bool { launchDirectly ?? false }
}
