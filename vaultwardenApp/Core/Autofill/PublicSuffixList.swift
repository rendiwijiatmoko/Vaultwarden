import Foundation

/// Finds the part of a host that one owner controls, using https://publicsuffix.org.
/// Private suffixes such as github.io are included.
nonisolated struct PublicSuffixList: Sendable {
    static let shared: PublicSuffixList? = {
        guard let url = Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat"),
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return PublicSuffixList(contents: contents)
    }()

    private var rules: Set<String> = []
    private var wildcards: Set<String> = []
    private var exceptions: Set<String> = []

    init(contents: String) {
        for line in contents.split(whereSeparator: \.isNewline) {
            guard !line.hasPrefix("//"),
                  let rule = line.split(whereSeparator: \.isWhitespace).first else { continue }
            if rule.hasPrefix("!") {
                exceptions.insert(Self.encoded(rule.dropFirst()))
            } else if rule.hasPrefix("*.") {
                wildcards.insert(Self.encoded(rule.dropFirst(2)))
            } else {
                rules.insert(Self.encoded(rule))
            }
        }
    }

    /// Returns nil when the host is itself a public suffix.
    func registrableDomain(of host: String) -> String? {
        let labels = host.split(separator: ".")
        guard labels.count > 1 else { return nil }
        let suffixes = labels.indices.map { labels[$0...].joined(separator: ".") }
        let suffixStart: Int
        if let exception = suffixes.firstIndex(where: exceptions.contains) {
            suffixStart = exception + 1
        } else {
            suffixStart = suffixes.indices.first { index in
                rules.contains(suffixes[index])
                    || (index + 1 < suffixes.count && wildcards.contains(suffixes[index + 1]))
            } ?? labels.count - 1
        }
        return suffixStart > 0 ? suffixes[suffixStart - 1] : nil
    }

    private static func encoded(_ domain: Substring) -> String {
        if domain.utf8.allSatisfy({ $0 < 128 }) { return domain.lowercased() }
        return URLComponents(string: "https://\(domain)")?.encodedHost?.lowercased() ?? domain.lowercased()
    }
}
