import Foundation

/// Groups origins by site (registrable domain, per the Public Suffix List) so that per-site quotas cannot be
/// multiplied by spreading load over subdomains (ADR 0013). Mirrors extension/src/background/site.ts.
public struct PublicSuffixList: Sendable {
    private let exact: Set<String>
    /// `*.x` rules, stored as `x`.
    private let wildcard: Set<String>
    /// `!x` rules, stored as `x`.
    private let exception: Set<String>

    /// `rules`: third_party/psl/public_suffix_rules.txt (one ASCII rule per line, IDN labels in punycode).
    public init(rules: String) {
        var exact = Set<String>()
        var wildcard = Set<String>()
        var exception = Set<String>()
        for line in rules.split(whereSeparator: \.isNewline) {
            let rule = line.trimmingCharacters(in: .whitespaces).lowercased()
            if rule.isEmpty || rule.hasPrefix("//") { continue }
            if rule.hasPrefix("!") {
                exception.insert(String(rule.dropFirst()))
            } else if rule.hasPrefix("*.") {
                wildcard.insert(String(rule.dropFirst(2)))
            } else {
                exact.insert(rule)
            }
        }
        self.exact = exact
        self.wildcard = wildcard
        self.exception = exception
    }

    public var isEmpty: Bool { exact.isEmpty && wildcard.isEmpty && exception.isEmpty }

    /// The registrable domain ("eTLD+1") of a lowercase ASCII host name, or nil when the host is itself a
    /// public suffix, is empty, or has empty labels (https://github.com/publicsuffix/list/wiki/Format).
    public func registrableDomain(_ host: String) -> String? {
        let host = host.lowercased()
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !labels.isEmpty, !labels.contains(where: \.isEmpty) else { return nil }
        // Longest match first; an exception rule is always longer than the wildcard it carves out of.
        var suffixLength = 1
        for start in labels.indices {
            let candidate = labels[start...].joined(separator: ".")
            if exception.contains(candidate) {
                suffixLength = labels.count - start - 1
                break
            }
            if exact.contains(candidate) || (start + 1 < labels.count && wildcard.contains(labels[(start + 1)...].joined(separator: "."))) {
                suffixLength = labels.count - start
                break
            }
        }
        guard labels.count > suffixLength else { return nil }
        return labels[(labels.count - suffixLength - 1)...].joined(separator: ".")
    }
}

/// What quotas are keyed on. Scheme and port are ignored: grouping more origins together only makes a
/// quota stricter for the group, never looser for anyone else.
public struct SiteKeys: Sendable {
    private let list: PublicSuffixList?

    public init(_ list: PublicSuffixList?) {
        self.list = list
    }

    /// Each host its own group: used when the list is unavailable (fails toward smaller groups, so a
    /// noisy site can only spread over its subdomains, as it could before per-site quotas).
    public static let perHost = SiteKeys(nil)

    /// The site of a serialized http(s) origin: its registrable domain, else its host (IP addresses,
    /// localhost, single-label hosts, public suffixes).
    public func site(of origin: String) -> String {
        guard let schemeEnd = origin.range(of: "://") else { return origin }
        var host = String(origin[schemeEnd.upperBound...])
        if host.hasPrefix("[") {
            // IPv6 literal: its own site.
            return host.split(separator: "]").first.map { $0 + "]" } ?? host
        }
        if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        if host.split(separator: ".").allSatisfy({ UInt8($0) != nil }) { return host }
        return list?.registrableDomain(host) ?? host
    }
}
