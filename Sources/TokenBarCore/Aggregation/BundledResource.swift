import Foundation

/// Locates bundled resources staged into the `.app` or source tree without using
/// SwiftPM's `Bundle.module` (which falls back to a hardcoded `.build` path that
/// can hang under LaunchServices/TCC).
public enum BundledResource {
    private static let bundleNames = [
        "TokenBar_TokenBarCore.bundle",
        "TokenBar_TokenBar.bundle",
    ]

    public static func url(named name: String, ext: String, devAnchor: String) -> URL? {
        let fm = FileManager.default
        let base = Bundle.main.bundleURL
        let execDir = Bundle.main.executableURL?.deletingLastPathComponent() ?? base
        let candidates = [
            base.appendingPathComponent("Contents/Resources/\(name).\(ext)"),
            base.appendingPathComponent("Resources/\(name).\(ext)"),
            execDir.appendingPathComponent("Contents/Resources/\(name).\(ext)"),
            execDir.appendingPathComponent("Resources/\(name).\(ext)"),
            URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support/TokenBar/runtime/Resources/\(name).\(ext)"),
        ]

        for bundleName in bundleNames {
            for bundleURL in [
                base.appendingPathComponent("Contents/Resources/\(bundleName)"),
                base.appendingPathComponent(bundleName),
                execDir.appendingPathComponent(bundleName),
            ] {
                if let bundle = Bundle(url: bundleURL),
                   let url = bundle.url(forResource: name, withExtension: ext) {
                    return url
                }
            }
        }

        for candidate in candidates {
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        // Development fallback: walk upward from `devAnchor` (`#filePath`) until finding
        // `Resources/<name>.<ext>` under the package module or Sources/TokenBarCore.
        var cursor = URL(fileURLWithPath: devAnchor).deletingLastPathComponent()
        for _ in 0..<5 {
            let direct = cursor.appendingPathComponent("Resources/\(name).\(ext)")
            if fm.fileExists(atPath: direct.path) { return direct }
            let core = cursor.appendingPathComponent("Sources/TokenBarCore/Resources/\(name).\(ext)")
            if fm.fileExists(atPath: core.path) { return core }
            cursor.deleteLastPathComponent()
        }
        return nil
    }
}
