import Foundation
import IsleCore

extension QuickOpenQuery {
    func score(title: String, context: String) -> Int? {
        guard !isEmpty else { return .zero }
        guard terms.allSatisfy({ !$0.tagOnly && $0.parents.isEmpty }) else { return nil }
        let titleKey = Organization.key(title)
        let contextKey = Organization.key(context)
        var total: Int = .zero
        for term in terms {
            let weight: QuickOpenPolicy.Weight
            if titleKey == term.name {
                weight = .exact
            } else if titleKey.hasPrefix(term.name) {
                weight = .prefix
            } else if titleKey.contains(term.name) {
                weight = .contains
            } else if contextKey.contains(term.name) {
                weight = .path
            } else {
                return nil
            }
            total += weight.rawValue
        }
        return total
    }
}

struct QuickOpenRanking<Value: Sendable>: Sendable {
    private struct Entry: Sendable {
        let score: Int
        let value: Value
    }

    private var entries: [Entry] = []
    private(set) var total: Int

    init(omitted: Int = .zero) {
        total = max(.zero, omitted)
    }

    var rows: [Value] {
        entries.map(\.value)
    }

    mutating func offer(_ value: @autoclosure () -> Value, score: Int) {
        total = Self.saturatingAdd(total, 1)
        guard QuickOpenPolicy.rowLimit > .zero else { return }
        if entries.count >= QuickOpenPolicy.rowLimit,
           let worst = entries.last,
           score <= worst.score {
            return
        }
        let entry = Entry(score: score, value: value())
        let index = insertionIndex(for: score)
        if entries.count >= QuickOpenPolicy.rowLimit {
            entries.removeLast()
        }
        entries.insert(entry, at: index)
    }

    private func insertionIndex(for score: Int) -> Int {
        var low = entries.startIndex
        var high = entries.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].score >= score {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }
}
