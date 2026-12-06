import CoreGraphics
import Foundation

struct DampedSpring {
    var position: CGFloat
    private(set) var velocity: CGFloat = 0

    mutating func advance(toward target: CGFloat, by seconds: Double,
                          frequency: CGFloat = 24, damping: CGFloat = 0.78) {
        // Closed-form underdamped solution. Animation remains stable if a display tick is late.
        let decay = frequency * damping
        let oscillation = frequency * sqrt(1 - damping * damping)
        let displacement = position - target
        let slope = (velocity + decay * displacement) / oscillation
        let sine = sin(oscillation * seconds)
        let cosine = cos(oscillation * seconds)
        let envelope = exp(-decay * seconds)
        let wave = displacement * cosine + slope * sine
        position = target + envelope * wave
        velocity = envelope * (oscillation * (-displacement * sine + slope * cosine) - decay * wave)
    }

    func hasSettled(at target: CGFloat) -> Bool {
        abs(position - target) < 0.3 && abs(velocity) < 4
    }
}
