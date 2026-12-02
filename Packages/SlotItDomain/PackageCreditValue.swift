// A transfer can mix fractional minor units from many receipts and prior transfers.
// Keep an exact, nonnegative fraction until the reporting currency rounds an individual use.
package struct PackageCreditValue {
    private var numerator: Digits
    // Prime powers let sums use the least common denominator. Each new factor comes
    // from a session count (at most one million), even when the denominator exceeds Int.
    private var denominator: [Int: Int] = [:]

    package init(minorUnits: Int = 0) {
        numerator = Digits(minorUnits)
    }

    package func share(_ count: Int, of sessions: Int) -> Self {
        if count == sessions { return self }
        var result = self
        result.numerator.multiply(by: count)
        var remaining = sessions
        var divisor = 2
        while divisor * divisor <= remaining {
            while remaining.isMultiple(of: divisor) {
                result.denominator[divisor, default: 0] += 1
                remaining /= divisor
            }
            divisor += 1
        }
        if remaining > 1 { result.denominator[remaining, default: 0] += 1 }
        result.reduce()
        return result
    }

    package static func += (lhs: inout Self, rhs: Self) {
        var other = rhs.numerator
        for (prime, power) in lhs.denominator {
            for _ in 0..<max(0, power - rhs.denominator[prime, default: 0]) {
                other.multiply(by: prime)
            }
        }
        for (prime, power) in rhs.denominator where power > lhs.denominator[prime, default: 0] {
            for _ in lhs.denominator[prime, default: 0]..<power {
                lhs.numerator.multiply(by: prime)
            }
            lhs.denominator[prime] = power
        }
        lhs.numerator.add(other)
        lhs.reduce()
    }

    package var roundedMinorUnits: Int {
        // Successive integer divisions give floor(2 * numerator / denominator).
        var twice = numerator
        twice.multiply(by: 2)
        for (prime, power) in denominator {
            for _ in 0..<power { twice.divide(by: prime) }
        }
        // A weighted per-session price stays within the largest source price.
        return (twice.intValue + 1) / 2
    }

    private mutating func reduce() {
        for (prime, power) in denominator {
            for _ in 0..<power {
                var quotient = numerator
                guard quotient.divide(by: prime) == 0 else { break }
                numerator = quotient
                denominator[prime, default: 0] -= 1
            }
            if denominator[prime] == 0 { denominator.removeValue(forKey: prime) }
        }
    }

    // Base-one-billion limbs keep each short multiplication and division within Int64.
    // The largest multiplier and divisor are bounded by the package session limit.
    private struct Digits {
        static let base = 1_000_000_000
        var limbs: [Int] = []

        init(_ value: Int) {
            var remaining = value
            while remaining > 0 {
                limbs.append(remaining % Self.base)
                remaining /= Self.base
            }
        }

        var intValue: Int {
            limbs.reversed().reduce(0) { $0 * Self.base + $1 }
        }

        mutating func multiply(by factor: Int) {
            var carry = 0
            for index in limbs.indices {
                let product = limbs[index] * factor + carry
                limbs[index] = product % Self.base
                carry = product / Self.base
            }
            if carry > 0 { limbs.append(carry) }
        }

        @discardableResult
        mutating func divide(by divisor: Int) -> Int {
            var remainder = 0
            for index in limbs.indices.reversed() {
                let partial = remainder * Self.base + limbs[index]
                limbs[index] = partial / divisor
                remainder = partial % divisor
            }
            while limbs.last == 0 { limbs.removeLast() }
            return remainder
        }

        mutating func add(_ other: Self) {
            if other.limbs.count > limbs.count {
                limbs.append(contentsOf: repeatElement(0, count: other.limbs.count - limbs.count))
            }
            var carry = 0
            for index in limbs.indices {
                let sum = limbs[index] + (index < other.limbs.count ? other.limbs[index] : 0) + carry
                limbs[index] = sum % Self.base
                carry = sum / Self.base
            }
            if carry > 0 { limbs.append(carry) }
        }
    }
}
