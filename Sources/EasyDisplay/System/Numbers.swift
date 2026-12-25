import Foundation

extension Double {
    /// Rounded to the nearest whole number, for showing.
    var whole: Int { Int(rounded()) }
}

func decimals(_ value: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", value) }

func percent(_ value: Double) -> String { "\((value * 100).whole)%" }

/// The straight line between the points either side of `x`, which are in order of x; flat past the ends.
func interpolate(_ x: Double, _ points: [(x: Double, y: Double)]) -> Double {
    guard let upper = points.firstIndex(where: { $0.x >= x }) else { return points[points.count - 1].y }
    guard upper > 0 else { return points[0].y }
    let a = points[upper - 1], b = points[upper]
    return a.y + (b.y - a.y) * (x - a.x) / (b.x - a.x)
}
