import Foundation

/// Signing in to a cookie-based drive on its own web page inside the app
/// (password or the page's QR code for the phone app). Sooogood observes only
/// cookies, never the form: once the session cookie appears, the cookies of
/// the drive's domains become the account's `cookie` value in OpenList.
public enum CloudWebLogin {
    public struct Site: Equatable, Sendable {
        public var page: URL
        /// Cookies are kept for these domains (and their subdomains).
        public var domains: [String]
        /// Signed in once all of these cookies are present.
        public var sessionCookies: Set<String>
    }

    public static func site(for provider: CloudProvider) -> Site? {
        switch provider {
        case .quark:
            return Site(page: URL(string: "https://pan.quark.cn/")!, domains: ["quark.cn"], sessionCookies: ["__pus", "__puus"])
        case .uc:
            return Site(page: URL(string: "https://drive.uc.cn/")!, domains: ["uc.cn"], sessionCookies: ["__pus", "__puus"])
        case .pan115:
            return Site(page: URL(string: "https://115.com/")!, domains: ["115.com"], sessionCookies: ["UID", "CID", "SEID"])
        case .terabox:
            return Site(page: URL(string: "https://www.terabox.com/")!, domains: ["terabox.com", "1024terabox.com"], sessionCookies: ["ndus"])
        default:
            return nil
        }
    }

    /// The `Cookie` header for the drive, or nil until it is signed in.
    public static func cookieHeader(_ cookies: [HTTPCookie], for provider: CloudProvider, now: Date = Date()) -> String? {
        guard let site = site(for: provider) else { return nil }
        let relevant = cookies.filter { cookie in
            if let expires = cookie.expiresDate, expires < now { return false }
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return site.domains.contains { domain == $0 || domain.hasSuffix("." + $0) } && !cookie.value.isEmpty
        }
        let names = Set(relevant.map(\.name))
        guard site.sessionCookies.isSubset(of: names) else { return nil }
        // One value per name; the most specific domain wins.
        var chosen: [String: HTTPCookie] = [:]
        for cookie in relevant.sorted(by: { $0.domain.count < $1.domain.count }) { chosen[cookie.name] = cookie }
        return chosen.keys.sorted().map { "\($0)=\(chosen[$0]!.value)" }.joined(separator: "; ")
    }
}
