import Foundation

public enum PathScope {
    // The same file is reachable as /Users/… and /System/Volumes/Data/Users/…, and as /var/… and /private/var/….
    // Scan scopes, mutation reports, and filesystem events do not agree on one spelling.
    public static func canonical(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let data = "/System/Volumes/Data"
        if path == data { return "/" }
        if path.hasPrefix(data + "/") { path.removeFirst(data.count) }
        for alias in ["/var", "/tmp", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            return "/private" + path
        }
        return path
    }

    public static func contains(_ scope: String, _ path: String) -> Bool {
        components(of: path, under: scope) != nil
    }

    public static func components(of path: String, under scope: String) -> [String]? {
        let scope = canonical(scope), path = canonical(path)
        if path == scope { return [] }
        let prefix = scope == "/" ? "/" : scope + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return path.dropFirst(prefix.count).split(separator: "/").map(String.init)
    }

    public static func overlaps(_ first: String, _ second: String) -> Bool {
        contains(first, second) || contains(second, first)
    }
}
