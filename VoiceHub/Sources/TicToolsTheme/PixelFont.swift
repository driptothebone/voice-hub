import AppKit
import CoreText
import SwiftUI

/// Press Start 2P (SIL OFL 1.1, bundled with the kit). Registered for this
/// process on first use. If the file cannot be found, pixel roles fall back to
/// a bold monospaced system font rather than failing.
public enum TicToolsPixelFont {
    public static let postScriptName = "PressStart2P-Regular"
    static let fileName = "PressStart2P-Regular"

    /// True once the face is usable in this process (registered by the kit, by
    /// `register(at:)`, or already by the app).
    public static var isAvailable: Bool { bundledRegistration || isRegistered }

    /// Registers a font file for this process, for apps that ship the face
    /// somewhere the kit does not look. Idempotent.
    @discardableResult
    public static func register(at url: URL) -> Bool {
        var error: Unmanaged<CFError>?
        _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        error?.release()
        return isRegistered
    }

    /// The pixel face at `size`. The face is drawn on an 8px grid: use whole
    /// multiples of 8pt (one or more points per font pixel) to stay crisp.
    public static func font(size: CGFloat) -> Font {
        isAvailable ? .custom(postScriptName, fixedSize: size)
            : .system(size: size, weight: .bold, design: .monospaced)
    }

    static var isRegistered: Bool { NSFont(name: postScriptName, size: 8) != nil }

    private static let bundledRegistration: Bool = {
        if isRegistered { return true }
        for url in candidateURLs() where FileManager.default.fileExists(atPath: url.path) {
            if register(at: url) { return true }
        }
        return false
    }()

    /// Where the file can be. Never `Bundle.module`: SwiftPM's accessor traps
    /// when its resource bundle is absent, which is the case in a hand-built
    /// app (Voice Hub S59 crash). So: the app's own Resources (an Xcode app
    /// that vendors the kit), then any `*_TicToolsTheme.bundle` SwiftPM made,
    /// beside the app, the executable, or the test bundle.
    static func candidateURLs() -> [URL] {
        var urls: [URL] = []
        if let url = Bundle.main.url(forResource: fileName, withExtension: "ttf") { urls.append(url) }
        let token = Bundle(for: BundleToken.self)
        let directories = [Bundle.main.resourceURL, Bundle.main.bundleURL,
                           Bundle.main.executableURL?.deletingLastPathComponent(),
                           token.resourceURL, token.bundleURL.deletingLastPathComponent()]
        var seen = Set<String>()
        for case let directory? in directories where seen.insert(directory.path).inserted {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names.sorted() where name.hasSuffix("_TicToolsTheme.bundle") {
                let bundle = directory.appendingPathComponent(name, isDirectory: true)
                if let url = Bundle(url: bundle)?.url(forResource: fileName, withExtension: "ttf") {
                    urls.append(url)
                } else {
                    // A flat SwiftPM bundle (no Contents/Resources).
                    urls.append(bundle.appendingPathComponent("\(fileName).ttf"))
                }
            }
        }
        return urls
    }
}

private final class BundleToken {}
