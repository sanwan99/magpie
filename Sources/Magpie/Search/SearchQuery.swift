import Foundation

/// Parsed search input — facets + free-text terms — that the repository can run.
/// Empty query (`isEmpty == true`) means "no filtering, show recent".
struct SearchQuery: Equatable, Sendable {
    /// Free-text terms. Each one must hit the FTS index. Empty = no text constraint.
    var terms: [String]
    /// Type whitelist. Empty = all types.
    var typeFilters: [ClipType]
    /// App bundle id whitelist. Empty = no constraint.
    var apps: [String]
    /// Tag whitelist. Empty = no constraint.
    var tags: [String]
    /// Whether to restrict to pinned items only.
    var pinnedOnly: Bool

    static let empty = SearchQuery(terms: [], typeFilters: [], apps: [], tags: [], pinnedOnly: false)

    // SQLite LIKE compares the encoded text. Canonically equivalent Swift
    // strings can produce different matches in notes, tags, and app filters.
    static func == (lhs: SearchQuery, rhs: SearchQuery) -> Bool {
        func sameBytes(_ left: String, _ right: String) -> Bool {
            left.utf8.elementsEqual(right.utf8)
        }
        return lhs.pinnedOnly == rhs.pinnedOnly && lhs.typeFilters == rhs.typeFilters
            && lhs.terms.elementsEqual(rhs.terms, by: sameBytes)
            && lhs.apps.elementsEqual(rhs.apps, by: sameBytes)
            && lhs.tags.elementsEqual(rhs.tags, by: sameBytes)
    }

    var isEmpty: Bool {
        terms.isEmpty && typeFilters.isEmpty && apps.isEmpty && tags.isEmpty && !pinnedOnly
    }
}
