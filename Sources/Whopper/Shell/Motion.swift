import AppKit
import SwiftUI

enum Motion: TimeInterval {
    case tooltipExit = 0.08
    case feedback = 0.10
    case shortExit = 0.12
    case quick = 0.15
    case windowHandoff = 0.16
    case standard = 0.17

    static let drawerRevealDelay: TimeInterval = 0.07

    private static let curve = (0.23, 1.0, 0.32, 1.0)

    var animation: Animation {
        let (x1, y1, x2, y2) = Self.curve
        return .timingCurve(x1, y1, x2, y2, duration: rawValue)
    }

    @MainActor
    func configure(_ context: NSAnimationContext) {
        let (x1, y1, x2, y2) = Self.curve
        context.duration = rawValue
        context.timingFunction = CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
    }
}
