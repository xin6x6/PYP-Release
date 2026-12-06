import CoreGraphics
import Foundation

struct DragTrajectory {
    private struct Sample {
        let point: CGPoint
        let time: Double
    }

    private var samples: [Sample]

    init(at point: CGPoint, time: Double) {
        samples = [Sample(point: point, time: time)]
    }

    mutating func record(_ point: CGPoint, at time: Double) {
        guard let last = samples.last, time > last.time, point != last.point else { return }
        let cutoff = time - 0.10
        while samples.count > 1 && samples[1].time <= cutoff { samples.removeFirst() }
        samples.append(Sample(point: point, time: time))
    }

    func releaseVelocity(at time: Double) -> CGPoint? {
        guard let first = samples.first, let last = samples.last, last.time > first.time else { return nil }
        let pause = max(0, time - last.time)
        guard pause < 0.14 else { return nil }
        let duration = max(1.0 / 120, last.time - max(first.time, last.time - 0.10))
        let start: CGPoint
        if samples.count > 1, last.time - first.time > duration {
            let next = samples[1]
            let fraction = min(1, (last.time - duration - first.time) / (next.time - first.time))
            start = CGPoint(x: first.point.x + (next.point.x - first.point.x) * fraction,
                            y: first.point.y + (next.point.y - first.point.y) * fraction)
        } else {
            start = first.point
        }
        let dx = last.point.x - start.x
        let dy = last.point.y - start.y
        let distance = hypot(dx, dy)
        guard distance >= 6 else { return nil }
        let freshness = 1 - max(0, pause - 0.035) / 0.105
        let speed = distance / duration * freshness
        guard speed >= 175 else { return nil }
        let launchSpeed = min(speed * 1.2, 2200)
        return CGPoint(x: dx / distance * launchSpeed, y: dy / distance * launchSpeed)
    }
}

struct ThrowMotion {
    private(set) var position: CGPoint
    private(set) var velocity: CGPoint
    private(set) var updatedAt: Double
    private(set) var isGrounded = false

    init(position: CGPoint, velocity: CGPoint, time: Double) {
        self.position = position
        self.velocity = velocity
        updatedAt = time
    }

    /// Returns true once the remaining movement is imperceptible.
    mutating func advance(to time: Double, within bounds: CGRect, gravity: Bool) -> Bool {
        let dt = min(0.05, max(0, time - updatedAt))
        updatedAt = time
        guard dt > 0 else { return false }
        let onFloor = gravity && position.y <= bounds.minY && velocity.y <= 0
        let decay: Double = gravity ? (onFloor ? 4.2 : 1.7) : 2.9
        let retainedSpeed = exp(-decay * dt)
        let travel = (1 - retainedSpeed) / decay
        position.x += velocity.x * travel
        velocity.x *= retainedSpeed
        if gravity {
            let previous = velocity.y
            velocity.y = max(-1600, velocity.y - 1700 * dt)
            position.y += (previous + velocity.y) / 2 * dt
        } else {
            position.y += velocity.y * travel
            velocity.y *= retainedSpeed
        }

        if position.x < bounds.minX || position.x > bounds.maxX {
            if (position.x < bounds.minX && velocity.x < 0) || (position.x > bounds.maxX && velocity.x > 0) {
                velocity.x *= -0.27
            }
            position.x = min(max(position.x, bounds.minX), bounds.maxX)
        }
        if position.y > bounds.maxY {
            if velocity.y > 0 { velocity.y *= -0.27 }
            position.y = bounds.maxY
        }
        if position.y <= bounds.minY {
            position.y = bounds.minY
            if gravity && velocity.y <= 0 {
                // The floor stops the fall but friction slows the horizontal throw over time.
                velocity.y = 0
                isGrounded = true
                return abs(velocity.x) < 16
            }
            if velocity.y < 0 { velocity.y *= -0.27 }
        }
        isGrounded = false
        return !gravity && hypot(velocity.x, velocity.y) < 16
    }
}
