import Foundation

extension ModelListing {
    /// How `wisp models list --sort` orders the models, as `Wisp.app`'s Models table sorts by a column
    /// ([ADR 0091](../../../../docs/decisions/0091-wisp-app-window.md)).
    public enum Order: String, CaseIterable, Sendable {
        /// By name, numbers compared as numbers.
        case name
        /// By runtime, then as listed.
        case runtime
        /// Largest first; a model whose size is not known last.
        case size
    }

    /// Whether `text` holds every word of `query`, ignoring case: the Models table's search field and
    /// `wisp models list QUERY` match alike. An empty query matches everything.
    ///
    /// - Parameters:
    ///   - text: What is searched: a model's name, runtime, and facts.
    ///   - query: The words typed.
    /// - Returns: True when every word is in the text.
    public static func matches(_ text: String, query: String) -> Bool {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        let lowered = text.lowercased()
        return words.allSatisfy { lowered.contains($0) }
    }

    /// `entries` in `order`; entries the order does not tell apart keep the order they came in.
    ///
    /// - Parameters:
    ///   - entries: The models, as listed.
    ///   - order: How to order them.
    /// - Returns: The models in order.
    static func sorted(_ entries: [Entry], by order: Order) -> [Entry] {
        let indexed = Array(entries.enumerated())
        return indexed.sorted { left, right in
            let (a, b) = (left.element, right.element)
            switch order {
            case .name:
                let compared = a.selection.description.localizedStandardCompare(b.selection.description)
                if compared != .orderedSame { return compared == .orderedAscending }
            case .runtime:
                let compared = a.runtime.localizedStandardCompare(b.runtime)
                if compared != .orderedSame { return compared == .orderedAscending }
            case .size:
                let (sizeA, sizeB) = (a.bytes ?? -1, b.bytes ?? -1)
                if sizeA != sizeB { return sizeA > sizeB }
            }
            return left.offset < right.offset
        }
        .map(\.element)
    }
}

extension ModelListing.Entry {
    /// What a search looks in: the name, the runtime, and every fact the listing shows about the model.
    public var searchText: String {
        [
            selection.description, runtime, parameters ?? "", format ?? "", detail,
            plainCapabilities.joined(separator: " "),
        ]
        .joined(separator: " ")
    }
}

extension ModelListing.Listing {
    /// The models whose name, runtime, or facts hold every word of `query`, in `order` (as listed when nil); the
    /// backends that did not answer are kept, so a missing model still has its reason.
    ///
    /// - Parameters:
    ///   - query: The words to match; empty matches every model.
    ///   - order: How to order them, or nil to keep the listing's order.
    /// - Returns: The listing.
    public func arranged(matching query: String, order: ModelListing.Order? = nil) -> ModelListing.Listing {
        let kept = entries.filter { ModelListing.matches($0.searchText, query: query) }
        return ModelListing.Listing(
            entries: order.map { ModelListing.sorted(kept, by: $0) } ?? kept, unreachable: unreachable)
    }
}
