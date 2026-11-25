/**
 * Groups origins by site (registrable domain, per the Public Suffix List) so a page cannot multiply its share
 * of the native message budget by spreading over subdomains (ADR 0013). Mirrors
 * app/SerialCore/Sources/Bridge/Site.swift; both are checked against the list's own test vectors.
 */
export class PublicSuffixList {
  private readonly exact = new Set<string>();
  /** `*.x` rules, stored as `x`. */
  private readonly wildcard = new Set<string>();
  /** `!x` rules, stored as `x`. */
  private readonly exception = new Set<string>();

  /** `rules`: third_party/psl/public_suffix_rules.txt (one ASCII rule per line, IDN labels in punycode). */
  constructor(rules: string) {
    for (const line of rules.split("\n")) {
      const rule = line.trim().toLowerCase();
      if (rule === "" || rule.startsWith("//")) continue;
      if (rule.startsWith("!")) this.exception.add(rule.slice(1));
      else if (rule.startsWith("*.")) this.wildcard.add(rule.slice(2));
      else this.exact.add(rule);
    }
  }

  /** The registrable domain of an ASCII host, or null if it is a public suffix or malformed. */
  registrableDomain(host: string): string | null {
    const labels = host.toLowerCase().split(".");
    if (labels.some((l) => l === "")) return null;
    // Longest match first; an exception rule is always longer than the wildcard it carves out of.
    let suffixLength = 1;
    for (let start = 0; start < labels.length; start++) {
      const candidate = labels.slice(start).join(".");
      if (this.exception.has(candidate)) {
        suffixLength = labels.length - start - 1;
        break;
      }
      if (this.exact.has(candidate) || (start + 1 < labels.length && this.wildcard.has(labels.slice(start + 1).join(".")))) {
        suffixLength = labels.length - start;
        break;
      }
    }
    if (labels.length <= suffixLength) return null;
    return labels.slice(labels.length - suffixLength - 1).join(".");
  }
}

/**
 * The site of a serialized http(s) origin: its registrable domain, else its host (IP addresses, localhost,
 * public suffixes). Scheme and port are ignored: grouping more origins only makes their shared share smaller.
 */
export function siteOf(origin: string, list: PublicSuffixList | null): string {
  let host: string;
  try {
    host = new URL(origin).hostname;
  } catch {
    return origin;
  }
  if (host.startsWith("[") || /^\d+(\.\d+){3}$/.test(host)) return host;
  return list?.registrableDomain(host) ?? host;
}
