import Foundation

/// Resolves the Kit home this process uses, so every consumer agrees on one
/// precedence order, the CLI's (ADR 0047).
///
/// A development bundle bound to a channel carries its isolated home in
/// `Info.plist` (`build_and_run.sh` writes `KitDevHome` when
/// `KIT_MACOS_CHANNEL` is set). Such a bundle uses that home unless
/// `KIT_DEV_HOME` names another, and ignores `KIT_HOME`: `open` passes its
/// caller's environment to the app, and every agent shell under a server
/// carries that server's `KIT_HOME`. Any other bundle carries no key, so
/// `KIT_HOME` wins when set and `~/.kit` otherwise.
public enum DevHomeResolver {
    /// Info.plist key carrying a channel-bound build's isolated Kit home.
    public static let infoKey = "KitDevHome"

    /// Resolves the home from process state.
    public static func resolve() -> URL {
        resolve(environment: ProcessInfo.processInfo.environment, bundledHome: Bundle.main.object(forInfoDictionaryKey: infoKey) as? String)
    }

    /// Resolves the home from explicit inputs, so the precedence is testable.
    public static func resolve(environment: [String: String], bundledHome: String?) -> URL {
        if let bundledHome, !bundledHome.isEmpty {
            let value = environment["KIT_DEV_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? bundledHome
            return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        }
        if let value = environment["KIT_HOME"], !value.isEmpty {
            return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        }
        return defaultHome
    }

    /// The home Kit uses when nothing names another: `~/.kit`.
    public static var defaultHome: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kit")
        #else
        // No Kit home runs on this platform; its servers are reached by URL.
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".kit")
        #endif
    }
}
