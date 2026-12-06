import AppKit
import ImageIO

final class SpriteView: NSView {
    static let size = NSSize(width: 184, height: 198)
    static let groundBaseline: Double = 12

    private struct Frame {
        let image: NSImage
        let rect: NSRect
        let pivotY: Double
        let angle: Double
        let scaleX: Double
        let scaleY: Double
        let flips: Bool
        let centerY: Double
        let bodyAngle: Double
        var pivotX: Double? = nil

        func draw(in context: CGContext, opacity: Double, offset: Double = 0,
                  stretch: Double = 0, tilt: Double = 0, rotation: Double = 0,
                  operation: NSCompositingOperation = .sourceOver) {
            context.saveGState()
            let x = pivotX ?? rect.midX
            context.translateBy(x: x, y: centerY + offset)
            context.rotate(by: rotation)
            context.translateBy(x: 0, y: pivotY - centerY)
            context.rotate(by: angle + tilt)
            context.scaleBy(x: (flips ? -1 : 1) * (scaleX - stretch * 0.45), y: scaleY + stretch)
            context.translateBy(x: -x, y: -pivotY)
            image.draw(in: rect, from: .zero, operation: operation, fraction: opacity,
                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
            context.restoreGState()
        }
    }

    private struct Layer {
        let frame: Frame
        let opacity: Double
        let offset: Double
        let stretch: Double
        let tilt: Double
        var rotation: Double = 0
    }

    private struct Transition {
        let source: [Layer]
        let keyframes: [Frame]
        let duration: Double
        let movement: Double
        let turn: Double
        let usesSingleFrame: Bool
        var keepsBaseline = false
    }

    private struct Clip {
        let frames: [NSImage]
        let leftFrames: [NSImage]?

        init?(artwork: SpriteArtwork, pose: Pose) {
            let name = pose.rawValue + "-frames"
            guard let image = artwork.source(named: name) else { return nil }
            let cell = 384
            let columns = image.width / cell
            let rows = image.height / cell
            guard columns > 0, rows > 0, columns * cell == image.width, rows * cell == image.height else { return nil }
            let cells = (0..<(columns * rows)).compactMap { index in
                let rect = CGRect(x: (index % columns) * cell, y: (index / columns) * cell, width: cell, height: cell)
                return image.cropping(to: rect)
            }
            guard cells.count == columns * rows else { return nil }
            func drawFrames(mirroredBadge: Bool) -> [NSImage] {
                cells.enumerated().map { index, cell in
                    let decorated = artwork.decorate(cell, frame: "\(name):\(index)", mirroredBadge: mirroredBadge)
                    return NSImage(cgImage: decorated, size: NSSize(width: 160, height: 160))
                }
            }
            frames = drawFrames(mirroredBadge: false)
            leftFrames = artwork.hasOverlay && pose != .hanging ? drawFrames(mirroredBadge: true) : nil
        }

        func sample(at time: Double, framesPerSecond: Double, facingLeft: Bool) -> NSImage {
            let frames = facingLeft ? leftFrames ?? self.frames : self.frames
            let index = Int(floor(time * framesPerSecond)) % frames.count
            return frames[(index + frames.count) % frames.count]
        }
    }

    private let sprites: [String: NSImage]
    private let leftSprites: [String: NSImage]
    private let clips: [Pose: Clip]
    private var pose: Pose = .standing
    private var transition: Transition?
    var isTransitioning: Bool { transition != nil }
    private var poseStarted = 0.0
    private var clock = 0.0
    private var facingLeft = false
    private var motionTime = 0.0
    private var lean = DampedSpring(position: 0)
    private var stretch = DampedSpring(position: 0)
    private var mouseDownPoint: NSPoint?
    private var pressedGrip: DragGrip?
    private var activeGrip: DragGrip?
    private(set) var didDrag = false
    var dragVelocity = NSPoint.zero
    var onPress: ((NSPoint, TimeInterval) -> Void)?
    var onDrag: ((NSPoint, TimeInterval) -> Void)?
    var onDrop: ((NSPoint, TimeInterval) -> Void)?
    var onMenu: ((NSEvent) -> Void)?

    init(provider: Provider) {
        let artwork = SpriteArtwork(provider: provider)
        var loaded: [String: NSImage] = [:]
        var left: [String: NSImage] = [:]
        var motion: [Pose: Clip] = [:]
        let keyframes = ["sit-bend", "sit-lower", "slump-lean", "slump-release", "pickup-ready", "pickup-tuck",
                         "land-contact", "land-recover", "work-reach", "work-release", "hang-reach", "hang-hook"]
        let gripFrames = DragGrip.allCases.flatMap { grip in
            ["lift-\(grip.rawValue)-a", "lift-\(grip.rawValue)-b"]
        }
        let names = Pose.allCases.map(\.rawValue) + ["walking-2", "climbing-2", "hanging-2"] + keyframes + gripFrames
        for name in names {
            guard let image = artwork.image(named: name) else { continue }
            let size = NSSize(width: image.width, height: image.height)
            loaded[name] = NSImage(cgImage: image, size: size)
        }
        if artwork.hasOverlay {
            for name in ["walking", "walking-2", "climbing", "climbing-2"] {
                if let image = artwork.image(named: name, mirroredBadge: true) {
                    left[name] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                }
            }
        }
        for pose in [Pose.walking, .climbing, .hanging] {
            if let clip = Clip(artwork: artwork, pose: pose) {
                motion[pose] = clip
            }
        }
        sprites = loaded
        leftSprites = left
        clips = motion
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        setAccessibilityRole(.image)
        setAccessibilityLabel("\(provider.title) 桌宠")
    }

    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(_ nextPose: Pose, at time: Double, facingLeft: Bool, reverseMotion: Bool = false,
                grounded: Bool = false) {
        let frameInterval = clock > 0 ? max(0, time - clock) : 0
        if clock == 0 { poseStarted = time }
        if nextPose != pose {
            transition = makeTransition(to: nextPose, facingLeft: facingLeft, grounded: grounded)
            if pose == .lifted { activeGrip = nil }
            pose = nextPose
            poseStarted = time
            motionTime = 0
            setAccessibilityValue(nextPose == .lifted ? activeGrip?.title ?? nextPose.title : nextPose.title)
        } else {
            motionTime += reverseMotion ? -frameInterval : frameInterval
        }
        let dt = min(0.08, frameInterval)
        lean.advance(toward: max(-0.29, min(0.29, -dragVelocity.x / 2000)), by: dt,
                     frequency: 13, damping: 0.64)
        stretch.advance(toward: max(-0.055, min(0.11, dragVelocity.y / 4800)), by: dt,
                        frequency: 16, damping: 0.72)
        clock = time
        self.facingLeft = facingLeft
        if let transition, time - poseStarted >= transition.duration {
            self.transition = nil
        }
        needsDisplay = true
    }

    func acceptsPointer(at point: NSPoint) -> Bool {
        guard let frame = currentFrame() else { return false }
        return frame.rect.insetBy(dx: -4, dy: -5).contains(point)
    }

    var spriteBounds: NSRect? { currentFrame()?.rect }
    var gripAnchor: NSPoint? {
        guard let grip = activeGrip, sprites["lift-\(grip.rawValue)-a"] != nil else { return nil }
        return grip.anchorInView
    }

    override func mouseDown(with event: NSEvent) {
        let point = screenLocation(of: event)
        mouseDownPoint = point
        if let rect = spriteBounds {
            let location = convert(event.locationInWindow, from: nil)
            let inverted = pose == .hanging || (pose == .lifted && activeGrip == .feet)
            pressedGrip = DragGrip.hit(location, within: rect, upsideDown: inverted)
        } else {
            pressedGrip = .chest
        }
        didDrag = false
        onPress?(point, event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseDownPoint else { return }
        let point = screenLocation(of: event)
        guard didDrag || hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) >= 2 else { return }
        if !didDrag {
            if pose == .lifted && pressedGrip != activeGrip {
                transition = Transition(source: presentation(), keyframes: [], duration: 0.22,
                                        movement: 0, turn: 0, usesSingleFrame: true)
                poseStarted = clock
            }
            activeGrip = pressedGrip
            if pose == .lifted { setAccessibilityValue(activeGrip?.title ?? pose.title) }
        }
        didDrag = true
        onDrag?(point, event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        pressedGrip = nil
        onDrop?(screenLocation(of: event), event.timestamp)
        didDrag = false
    }

    override func rightMouseDown(with event: NSEvent) { onMenu?(event) }

    private func screenLocation(of event: NSEvent) -> NSPoint {
        guard let window, event.window === window else { return NSEvent.mouseLocation }
        return window.convertPoint(toScreen: event.locationInWindow)
    }

    private var elapsed: Double { max(0, clock - poseStarted) }

    private func currentFrame() -> Frame? {
        if pose == .lifted, let grip = activeGrip, let pickup = gripFrame(for: grip) {
            return pickup
        }
        let fps: Double
        switch pose {
        case .walking: fps = 12
        case .climbing: fps = 10
        case .hanging: fps = 6
        default: fps = 0
        }
        let turnsLeft = facingLeft && (pose == .walking || pose == .climbing)
        if let image = clips[pose]?.sample(at: motionTime, framesPerSecond: fps, facingLeft: turnsLeft) {
            let topAnchor = pose == .hanging
            let baseline = topAnchor ? bounds.height - 12 - 160 : 12
            let rect = NSRect(x: bounds.midX - 80, y: baseline, width: 160, height: 160)
            return Frame(image: image, rect: rect, pivotY: topAnchor ? rect.maxY : rect.minY,
                         angle: 0, scaleX: 1, scaleY: 1, flips: turnsLeft,
                         centerY: topAnchor ? rect.maxY - 66 : rect.minY + 66,
                         bodyAngle: topAnchor ? (facingLeft ? -.pi : .pi) : 0)
        }
        let alternate = fps > 0 && Int(floor(motionTime * fps / 4)) % 2 != 0
        let name = alternate && sprites[pose.rawValue + "-2"] != nil ? pose.rawValue + "-2" : pose.rawValue
        let image = (turnsLeft ? leftSprites[name] : nil) ?? sprites[name] ?? sprites["standing"]
        guard let image else { return nil }
        let maxHeight: Double = (pose == .seated || pose == .exhausted) ? 119 : 131
        let wave = sin(elapsed * 7)
        switch pose {
        case .lifted:
            return frame(image, height: maxHeight, baseline: 32, pinnedTop: true,
                         angle: lean.position + wave * 0.033, sx: 1 - stretch.position * 0.42, sy: 1 + stretch.position)
        case .hanging:
            return frame(image, height: maxHeight, baseline: -1, pinnedTop: true, angle: 0.06 * sin(elapsed * 3),
                         bodyAngle: facingLeft ? -.pi : .pi)
        case .coding, .terminal, .writing:
            return frame(image, height: maxHeight, baseline: 12 + 1.2 * abs(wave),
                         angle: 0.014 * wave, sy: 1 + 0.012 * wave)
        case .browsing, .waiting, .tired, .asking, .permission:
            return frame(image, height: maxHeight, angle: 0.026 * sin(elapsed * 3), sy: 1 + 0.017 * sin(elapsed * 3))
        default:
            return frame(image, height: maxHeight, sy: 1 + 0.012 * sin(elapsed * 2.5), flips: turnsLeft)
        }
    }

    private func gripFrame(for grip: DragGrip) -> Frame? {
        let label = "lift-\(grip.rawValue)"
        let alternate = elapsed.truncatingRemainder(dividingBy: 0.30) >= 0.15
        guard let image = (alternate ? sprites[label + "-b"] : nil) ?? sprites[label + "-a"] else { return nil }
        let scale = min(131 / image.size.height, 137 / image.size.width)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let anchor = grip.anchorInView
        let attachment = grip.anchorInSprite
        let origin = NSPoint(x: anchor.x - attachment.x * size.width, y: anchor.y - attachment.y * size.height)
        let flutter = grip == .chest ? 0.025 : 0.052
        return Frame(image: image, rect: NSRect(origin: origin, size: size),
                     pivotY: anchor.y, angle: lean.position + sin(elapsed * 8) * flutter,
                     scaleX: 1 - stretch.position * 0.42, scaleY: 1 + stretch.position,
                     flips: false, centerY: anchor.y, bodyAngle: grip.bodyAngle, pivotX: anchor.x)
    }

    private func frame(_ image: NSImage, height: Double = 131, baseline: Double = SpriteView.groundBaseline, pinnedTop: Bool = false,
                       angle: Double = 0, sx: Double = 1, sy: Double = 1, flips: Bool = false,
                       bodyAngle: Double = 0) -> Frame {
        let scale = min(height / image.size.height, 165 / image.size.width)
        let fitted = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let y = baseline < 0 ? bounds.height - fitted.height - 12 : baseline
        let rect = NSRect(x: bounds.midX - fitted.width / 2, y: y, width: fitted.width, height: fitted.height)
        return Frame(image: image, rect: rect, pivotY: pinnedTop ? rect.maxY : rect.minY,
                     angle: angle, scaleX: sx, scaleY: sy, flips: flips, centerY: rect.midY, bodyAngle: bodyAngle)
    }

    private func makeTransition(to next: Pose, facingLeft: Bool, grounded: Bool) -> Transition? {
        if pose == .lifted, grounded, let contact = sprites["land-contact"] {
            let first = Layer(frame: frame(contact, height: 111), opacity: 1, offset: 0, stretch: 0, tilt: 0)
            let nextStage = next.isInChair ? "sit-lower" : "land-recover"
            let recovery = sprites[nextStage].map { frame($0, height: next.isInChair ? 120 : 124) }
            return Transition(source: [first], keyframes: recovery.map { [$0] } ?? [], duration: 0.24,
                              movement: 0, turn: 0, usesSingleFrame: true, keepsBaseline: true)
        }
        let source = presentation()
        guard !source.isEmpty else { return nil }
        let sourceInChair = pose.isInChair
        let targetInChair = next.isInChair
        let targetedPickup = next == .lifted && gripAnchor != nil
        let flips = pose == .hanging ? self.facingLeft : facingLeft
        let angleDirection = flips ? -1.0 : 1.0
        let names: [String]
        let duration: Double
        let movement: Double
        let turn: Double
        switch (pose, next) {
        case (_, .lifted) where targetedPickup:
            (names, duration, movement, turn) = ([], 0.24, 0, -0.03)
        case (_, .lifted):
            (names, duration, movement, turn) = (["pickup-ready", "pickup-tuck"], 0.29, 5, -0.06)
        case (.lifted, _) where targetInChair:
            (names, duration, movement, turn) = (["land-contact", "sit-lower"], 0.40, -3, 0.06)
        case (.lifted, _):
            (names, duration, movement, turn) = (["land-contact", "land-recover"], 0.37, -3, 0.07)
        case (.seated, .exhausted):
            (names, duration, movement, turn) = (["slump-lean", "slump-release"], 0.54, -2, 0.045)
        case (.exhausted, .seated):
            (names, duration, movement, turn) = (["slump-release", "slump-lean"], 0.46, 2, -0.055)
        case (.climbing, .hanging):
            (names, duration, movement, turn) = (["hang-reach", "hang-hook"], 0.57, 2, 0.06)
        case (.hanging, .climbing):
            (names, duration, movement, turn) = (["hang-hook", "hang-reach"], 0.52, 2, -0.06)
        case (_, .hanging), (.hanging, _):
            (names, duration, movement, turn) = (next == .hanging ? ["hang-reach", "hang-hook"] : ["hang-hook", "hang-reach"],
                                                  0.49, 3, 0.07)
        case (_, _) where targetInChair:
            let stages = next == .exhausted ? ["sit-bend", "sit-lower", "slump-release"] : ["sit-bend", "sit-lower"]
            (names, duration, movement, turn) = (stages, next == .exhausted ? 0.67 : 0.5, -3, -0.025)
        case (_, _) where sourceInChair:
            let stages = pose == .exhausted ? ["slump-lean", "sit-lower", "sit-bend"] : ["sit-lower", "sit-bend"]
            (names, duration, movement, turn) = (stages, 0.52, 3, 0.035)
        case (_, .coding):
            (names, duration, movement, turn) = (["work-reach"], 0.34, -2, -0.043)
        case (.coding, _):
            (names, duration, movement, turn) = (["work-release"], 0.34, 2, 0.043)
        default:
            (names, duration, movement, turn) = ([], 0.28, 3, 0.045)
        }
        let frames = names.compactMap { name -> Frame? in
            guard let image = sprites[name] else { return nil }
            switch name {
            case "pickup-ready": return frame(image, baseline: 16)
            case "pickup-tuck": return frame(image, baseline: 24, pinnedTop: true)
            case "land-contact": return frame(image, height: 111)
            case "land-recover": return frame(image, height: 124)
            case "sit-bend", "sit-lower": return frame(image, height: name == "sit-bend" ? 126 : 120)
            case "slump-lean", "slump-release": return frame(image, height: 119)
            case "hang-reach":
                return frame(image, height: 128, baseline: 31, pinnedTop: true, flips: flips,
                             bodyAngle: angleDirection * 0.25)
            case "hang-hook":
                return frame(image, height: 126, baseline: 49, pinnedTop: true, flips: flips,
                             bodyAngle: angleDirection * 2.43)
            default: return frame(image)
            }
        }
        return Transition(source: source, keyframes: frames, duration: duration, movement: movement, turn: turn,
                          usesSingleFrame: clips[pose] != nil || clips[next] != nil || targetedPickup)
    }

    private func presentation() -> [Layer] {
        guard let target = currentFrame() else { return [] }
        let steady = Layer(frame: target, opacity: 1, offset: 0, stretch: 0, tilt: 0)
        guard let transition else { return [steady] }
        let progress = min(1, elapsed / transition.duration)
        guard progress < 1 else { return [steady] }
        let timeline = progress * Double(transition.keyframes.count + 1)
        let beat = Int(timeline)
        let fraction = timeline - Double(beat)
        let blend = fraction * fraction * (3 - 2 * fraction)
        let from = beat == 0 ? transition.source :
            [Layer(frame: transition.keyframes[beat - 1], opacity: 1, offset: 0, stretch: 0, tilt: 0)]
        let to = beat < transition.keyframes.count ? transition.keyframes[beat] : target
        if transition.keepsBaseline {
            return blend < 0.5 ? from : [Layer(frame: to, opacity: 1, offset: 0, stretch: 0, tilt: 0)]
        }

        // Anticipation, weight transfer, then a small rebound as the new pose settles.
        let brace = sin(.pi * min(1, progress / 0.52))
        let rebound = progress > 0.5 ? sin(.pi * (progress - 0.5) / 0.5) : 0
        let offset = transition.movement * (brace - 0.24 * rebound)
        let compression = -0.065 * brace + 0.025 * rebound
        let tilt = transition.turn * (brace - 0.45 * rebound)
        let combinedOpacity = from.reduce(0) { $0 + $1.opacity }
        let sourceCenter = from.reduce(0) { $0 + ($1.frame.centerY + $1.offset) * $1.opacity } / combinedOpacity
        let sourceAngle = from.reduce(0) { $0 + ($1.frame.bodyAngle + $1.rotation) * $1.opacity } / combinedOpacity
        let moveToCenter = (to.centerY - sourceCenter) * blend
        let moveFromCenter = (sourceCenter - to.centerY) * (1 - blend)
        let turnBetween = atan2(sin(to.bodyAngle - sourceAngle), cos(to.bodyAngle - sourceAngle))
        // Keep the rotation continuous through inversion while limiting the time both silhouettes are visible.
        let overlap = abs(turnBetween) > 0.75 ? 0.32 : 0.72
        let reveal = min(1, max(0, (blend - 0.5) / overlap + 0.5))
        let mix = reveal * reveal * (3 - 2 * reveal)
        var layers = from.map {
            Layer(frame: $0.frame, opacity: $0.opacity * (1 - mix),
                  offset: $0.offset + offset + moveToCenter, stretch: $0.stretch + compression, tilt: $0.tilt + tilt,
                  rotation: $0.rotation + turnBetween * blend)
        }
        layers.append(Layer(frame: to, opacity: mix, offset: offset + moveFromCenter, stretch: compression, tilt: tilt,
                            rotation: -turnBetween * (1 - blend)))
        if transition.usesSingleFrame, let sharp = layers.max(by: { $0.opacity < $1.opacity }) {
            return [Layer(frame: sharp.frame, opacity: 1, offset: sharp.offset, stretch: sharp.stretch,
                          tilt: sharp.tilt, rotation: sharp.rotation)]
        }
        return layers.filter { $0.opacity >= 0.005 }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        render(in: context)
    }

    private func render(in context: CGContext) {
        let layers = presentation()
        if layers.count > 1 {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            for layer in layers {
                layer.frame.draw(in: context, opacity: layer.opacity, offset: layer.offset,
                                 stretch: layer.stretch, tilt: layer.tilt, rotation: layer.rotation, operation: .plusLighter)
            }
            context.endTransparencyLayer()
        } else if let layer = layers.first {
            layer.frame.draw(in: context, opacity: layer.opacity, offset: layer.offset,
                             stretch: layer.stretch, tilt: layer.tilt, rotation: layer.rotation)
        }
        let accentOpacity = min(1, elapsed / (transition?.duration ?? 0.19))
        if pose == .offline { drawSpinner(at: elapsed, opacity: accentOpacity) }
        drawActivityAccent(in: context, at: elapsed, opacity: accentOpacity)
    }

    private func drawSpinner(at time: Double, opacity: Double) {
        let center = NSPoint(x: bounds.midX, y: (currentFrame()?.rect.maxY ?? 140) + 22)
        for dot in 0..<12 {
            let angle = Double(dot) * .pi / 6 - time * 5.5
            let point = NSPoint(x: center.x + cos(angle) * 11, y: center.y + sin(angle) * 11)
            NSColor(calibratedRed: 0.36, green: 0.48, blue: 0.92, alpha: opacity * (0.2 + Double(dot) * 0.065)).setFill()
            NSBezierPath(ovalIn: NSRect(x: point.x - 1.75, y: point.y - 1.75, width: 3.5, height: 3.5)).fill()
        }
    }

    // Activity marks are artwork. Draw paths directly so rendering them never depends on font fallback.
    private static let activityAccents: [Pose: (color: NSColor, marks: [CGPath])] = {
        func stroke(_ points: CGPoint...) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: points)
            return path
        }

        let brace = CGMutablePath()
        brace.move(to: CGPoint(x: 2.5, y: 4))
        brace.addQuadCurve(to: CGPoint(x: 0, y: 2.5), control: CGPoint(x: 0, y: 4))
        brace.addQuadCurve(to: CGPoint(x: -2, y: 0), control: CGPoint(x: 0, y: 0))
        brace.addQuadCurve(to: CGPoint(x: 0, y: -2.5), control: CGPoint(x: 0, y: 0))
        brace.addQuadCurve(to: CGPoint(x: 2.5, y: -4), control: CGPoint(x: 0, y: -4))
        var mirror = CGAffineTransform(scaleX: -1, y: 1)
        let closingBrace = brace.copy(using: &mirror) ?? brace

        let semicolon = CGMutablePath()
        semicolon.addLines(between: [CGPoint(x: 0, y: 2.3), CGPoint(x: 0, y: 2)])
        semicolon.move(to: CGPoint(x: 0.4, y: -0.3))
        semicolon.addQuadCurve(to: CGPoint(x: -0.7, y: -2.8), control: CGPoint(x: 0.5, y: -1.5))

        let sparkle = CGMutablePath()
        sparkle.addLines(between: [
            CGPoint(x: 0, y: 4), CGPoint(x: 1.2, y: 1.2), CGPoint(x: 4, y: 0), CGPoint(x: 1.2, y: -1.2),
            CGPoint(x: 0, y: -4), CGPoint(x: -1.2, y: -1.2), CGPoint(x: -4, y: 0), CGPoint(x: -1.2, y: 1.2),
        ])
        sparkle.closeSubpath()

        let dot = stroke(CGPoint(x: -0.35, y: 0), CGPoint(x: 0.35, y: 0))
        return [
            .coding: (.systemIndigo, [brace, closingBrace, semicolon]),
            .terminal: (.systemTeal, [
                stroke(CGPoint(x: -2.5, y: 2.5), CGPoint(x: 2.5, y: 0), CGPoint(x: -2.5, y: -2.5)),
                stroke(CGPoint(x: -2.5, y: -2.5), CGPoint(x: 2.5, y: -2.5)),
            ]),
            .waiting: (.systemOrange, [dot, dot, dot]),
            .browsing: (.systemBlue, [sparkle, sparkle]),
            .writing: (.systemPurple, [dot, stroke(CGPoint(x: -3.5, y: 0), CGPoint(x: 3.5, y: 0)), dot]),
        ]
    }()

    private func drawActivityAccent(in context: CGContext, at time: Double, opacity: Double) {
        guard opacity > 0, let (color, marks) = Self.activityAccents[pose] else { return }
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(pose == .waiting ? 2.3 : 1.3)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for (index, mark) in marks.enumerated() {
            let phase = (time * 1.45 + Double(index) / Double(marks.count)).truncatingRemainder(dividingBy: 1)
            let x = bounds.midX + (Double(index) - Double(marks.count - 1) / 2) * 11
            context.saveGState()
            context.translateBy(x: x, y: 154 + phase * 13)
            context.setAlpha(opacity * 0.9 * sin(.pi * phase))
            context.addPath(mark)
            context.strokePath()
            context.restoreGState()
        }
        context.restoreGState()
    }
}
