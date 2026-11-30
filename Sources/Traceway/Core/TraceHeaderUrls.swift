import Foundation

/// How an entry of `propagateTraceHeaderUrls` is matched against a request
/// URL: as a prefix, and one that names a host matches that host only.
enum TraceHeaderUrls {
    /// Whether a request to `url` matches `entry`.
    ///
    /// The entry is a prefix of the URL. Its scheme and authority (up to the
    /// first `/`, `?` or `#` after `://`) compare without regard to case,
    /// the rest as written. An entry that ends inside the authority
    /// (`https://api.example.com`) names the whole host: the URL ends
    /// there, or goes on with `/`, `?` or `#`, or with a port when the entry
    /// has none. As a plain prefix it also matched
    /// `https://api.example.com.other.net/` and
    /// `https://api.example.com@other.host/`, and those hosts were sent the
    /// header. An entry without `://` or with nothing after it (`http`,
    /// `https://`) names no host and stays a plain prefix.
    static func matches(_ entry: String, _ url: String) -> Bool {
        let entryBytes = Array(entry.utf8), urlBytes = Array(url.utf8)
        guard let authorityStart = afterSchemeSeparator(entryBytes), authorityStart < entryBytes.count else {
            return url.hasPrefix(entry)
        }
        let authorityEnd = entryBytes[authorityStart...].firstIndex(where: endsAuthority) ?? entryBytes.count
        guard urlBytes.count >= entryBytes.count else { return false }
        for index in 0..<authorityEnd where lowercased(urlBytes[index]) != lowercased(entryBytes[index]) {
            return false
        }
        for index in authorityEnd..<entryBytes.count where urlBytes[index] != entryBytes[index] {
            return false
        }
        // The entry goes on past its authority: the host is whole already.
        guard authorityEnd == entryBytes.count else { return true }
        let rest = urlBytes[entryBytes.count...]
        guard let next = rest.first else { return true }
        if endsAuthority(next) { return true }
        guard next == colon, !hasPort(entryBytes[authorityStart...]) else { return false }
        // A port, then the end of the authority: `:8443/x`, not `:pass@host`.
        let afterDigits = rest.dropFirst().drop(while: isDigit)
        guard afterDigits.count < rest.count - 1 else { return false }
        return afterDigits.first.map(endsAuthority) ?? true
    }

    private static let colon = UInt8(ascii: ":")

    /// The index after the first `://`, nil without one.
    private static func afterSchemeSeparator(_ bytes: [UInt8]) -> Int? {
        let separator = Array("://".utf8)
        guard bytes.count >= separator.count else { return nil }
        for start in 0...(bytes.count - separator.count)
        where bytes[start..<(start + separator.count)].elementsEqual(separator) {
            return start + separator.count
        }
        return nil
    }

    private static func endsAuthority(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#")
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    /// ASCII letters only: a scheme and a host in a request URL are ASCII.
    private static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 32 : byte
    }

    /// Whether an authority ends with a port: a `:` after the host, which
    /// for an IPv6 host is after its closing bracket (`[::1]:8080`).
    private static func hasPort(_ authority: ArraySlice<UInt8>) -> Bool {
        var host = authority
        if let user = host.lastIndex(of: UInt8(ascii: "@")) { host = host[(user + 1)...] }
        if let bracket = host.lastIndex(of: UInt8(ascii: "]")) { host = host[(bracket + 1)...] }
        return host.contains(colon)
    }
}
