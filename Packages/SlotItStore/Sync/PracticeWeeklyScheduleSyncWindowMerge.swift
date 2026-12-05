import Foundation

struct PracticeWeeklyScheduleSyncWindowMerge {
    let windows: [Range<Int>]
    let alternatives: [[Range<Int>]]

    init?(base: [Range<Int>], left: [Range<Int>], right: [Range<Int>]) {
        // The whole-day save carries no stable window IDs. Only match windows
        // whose positive overlap identifies exactly one member of the base.
        guard base.count > 1 else { return nil }
        let leftAnchored = Self.hasOneToOneOverlap(left, in: base)
        let rightAnchored = Self.hasOneToOneOverlap(right, in: base)
        if !leftAnchored || !rightAnchored {
            guard leftAnchored != rightAnchored, let combined = Self.mergingIsolatedSplit(
                leftAnchored ? right : left, with: leftAnchored ? left : right, in: base)
            else { return nil }
            windows = combined
            alternatives = []
            return
        }

        var disputed = Set(base.indices.filter { left[$0] != right[$0] && left[$0] != base[$0] && right[$0] != base[$0] })
        let compatible = base.indices.map { index in
            left[index] == base[index] ? right[index] : left[index]
        }
        while true {
            let choices = [base, left, right].map { option in
                base.indices.map { disputed.contains($0) ? option[$0] : compatible[$0] }
            }
            let touching = choices.flatMap { option in
                option.indices.dropLast().filter { option[$0].upperBound >= option[$0 + 1].lowerBound }
            }
            if touching.isEmpty {
                windows = choices[0]
                alternatives = disputed.isEmpty ? [] : Array(choices.dropFirst())
                return
            }
            // Both neighboring windows belong to the choice if combining
            // their edges would overlap or collapse two windows into one.
            let joined = Set(touching.flatMap { [$0, $0 + 1] })
            guard !joined.isSubset(of: disputed) else { return nil }
            disputed.formUnion(joined)
        }
    }

    private static func hasOneToOneOverlap(_ windows: [Range<Int>], in base: [Range<Int>]) -> Bool {
        windows.count == base.count && zip(windows, base).allSatisfy { edited, original in
            edited.overlaps(original) && base.filter { edited.overlaps($0) }.count == 1
        }
    }

    private static func mergingIsolatedSplit(_ split: [Range<Int>], with edited: [Range<Int>],
                                            in base: [Range<Int>]) -> [Range<Int>]? {
        guard split.count > base.count, let index = base.indices.first(where: { split[$0] != base[$0] }),
              edited[index] == base[index] else { return nil }
        let end = index + 1 + split.count - base.count
        let parts = split[index..<end]
        let original = base[index]
        guard parts.first?.lowerBound == original.lowerBound, parts.last?.upperBound == original.upperBound,
              split[end...] == base[(index + 1)...],
              parts.allSatisfy({ !$0.isEmpty && original.lowerBound <= $0.lowerBound && $0.upperBound <= original.upperBound })
        else { return nil }
        var combined = edited
        combined.replaceSubrange(index...index, with: parts)
        guard zip(combined, combined.dropFirst()).allSatisfy({ first, second in first.upperBound < second.lowerBound })
        else { return nil }
        return combined
    }
}
