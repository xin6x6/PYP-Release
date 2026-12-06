import AppKit

final class PetWindow {
    private struct Movement {
        let from: NSPoint
        let to: NSPoint
        let pose: Pose
        let duration: Double
        var facingLeft: Bool
    }

    private struct Drag {
        var grabOffset: NSPoint
        var usesGripAnchor = false
        var x: DampedSpring
        var y: DampedSpring
        var target: NSPoint
        var updatedAt: Double
        var trajectory: DragTrajectory
        var releasedAt: Double?
    }

    let provider: Provider
    let panel: NSPanel
    private let view: SpriteView
    private var model = ProviderState()
    private var preview: Pose?
    private var holding = false
    private var motions: [Movement] = []
    private var motionStarted = 0.0
    private var nextIdle = 0.0
    private var willExit = false
    private var away = false
    private var home: NSPoint
    private var displayed = false
    private var scale: Double
    private var drag: Drag?
    private var flight: (motion: ThrowMotion, screen: NSScreen)?
    private var gravity = false
    private var fall: (y: Double, velocity: Double, updatedAt: Double)?
    private var dropVelocity = 0.0
    private var fallingAfterDrop = false
    private var connected = true
    private var online = true
    private var willEnter = false
    private var usage: [UsageReading] = []
    private let capsule = UsageCapsule()

    init(provider: Provider, offset: Int, scale: Double, menu: @escaping (Provider, NSEvent, NSView) -> Void) {
        self.provider = provider
        self.scale = scale
        view = SpriteView(provider: provider)
        let size = NSSize(width: SpriteView.size.width * scale, height: SpriteView.size.height * scale)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        let safe = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        home = NSPoint(x: max(safe.minX, safe.maxX - size.width - 20 - Double(offset) * 151 * scale), y: safe.minY + 12)
        panel.title = "PYP • \(provider.title)"
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // Matches the sRGB artwork, so frames need no per-pixel color conversion and use an 8-bit backing store.
        panel.colorSpace = .sRGB
        panel.setFrameOrigin(home)
        applyViewSize(size)
        view.onPress = { [weak self] in self?.press(at: $0, time: $1) }
        view.onDrag = { [weak self] in self?.follow($0, time: $1) }
        view.onDrop = { [weak self] in self?.drop(at: $0, time: $1) }
        view.onMenu = { [weak view] event in
            guard let view else { return }
            menu(provider, event, view)
        }
    }

    func show() {
        displayed = true
        if connected || preview != nil {
            if !online || panel.isVisible { recall() } else { walkIn() }
        } else {
            // A disconnected client stays off screen until it connects again.
            away = true
            panel.orderOut(nil)
        }
    }

    func hide() {
        displayed = false
        capsule.hide(animated: false)
        resetHandling()
        panel.orderOut(nil)
    }

    func receive(_ event: PetEvent) {
        model.receive(event, now: Date())
        guard event.activity != .quota, event.activity != .output, !willEnter, connected || preview != nil else { return }
        cancelMotion()
        if away && displayed { recall() }
    }

    /// Connection changes make the pet walk off screen or walk back in.
    func setConnected(_ value: Bool) {
        guard value != connected else { return }
        connected = value
        if !value {
            capsule.hide()
            model.clearDetails()
        }
        // Leaving is started from `update`, so previews and timing stay in one place.
        if value && online && displayed && (away || willExit || !panel.isVisible) { walkIn() }
    }

    func setUsage(_ readings: [UsageReading]) {
        usage = readings
    }

    func preview(_ pose: Pose?) {
        preview = pose
        recall()
    }

    func recall() {
        model.touch(Date())
        guard connected || preview != nil else { return }
        cancelMotion()
        if away {
            away = false
            panel.setFrameOrigin(clamped(home, in: currentScreen().visibleFrame))
        }
        if displayed && !panel.isVisible { panel.orderFrontRegardless() }
    }

    func setManualQuota(_ remaining: Double?) {
        model.manualQuota = remaining
    }

    func setGravity(_ enabled: Bool) {
        gravity = enabled
        fall = nil
        dropVelocity = 0
        fallingAfterDrop = false
    }

    func setScale(_ newScale: Double) {
        guard newScale != scale else { return }
        let safe = currentScreen().visibleFrame
        cancelMotion()
        let old = panel.frame
        let size = NSSize(width: SpriteView.size.width * newScale, height: SpriteView.size.height * newScale)
        let centerShift = (old.width - size.width) / 2
        scale = newScale
        resetHandling()
        panel.setFrame(NSRect(x: old.minX + centerShift, y: old.minY, width: size.width, height: size.height), display: false)
        applyViewSize(size)
        home = clamped(NSPoint(x: home.x + centerShift, y: home.y), in: safe)
        if !away {
            panel.setFrameOrigin(clamped(panel.frame.origin, in: safe))
        }
    }

    private func applyViewSize(_ size: NSSize) {
        view.frame = NSRect(origin: .zero, size: size)
        view.bounds = NSRect(origin: .zero, size: SpriteView.size)
        view.needsDisplay = true
    }

    func stopRoaming() {
        guard !motions.isEmpty, !willExit else { return }
        cancelMotion()
        panel.setFrameOrigin(clamped(panel.frame.origin, in: currentScreen().visibleFrame))
    }

    /// True while position or pose changes quickly enough that frames must come at the full display rate.
    /// Standing, working and resting poses only breathe slowly and look the same at a lower rate.
    var needsSmoothFrames: Bool {
        displayed && panel.isVisible && (!motions.isEmpty || drag != nil || flight != nil || fall != nil
            || holding || fallingAfterDrop || view.isTransitioning)
    }

    func update(at time: Double, now: Date, online: Bool, roam: Bool, idleDelay: Double) {
        if online && !self.online { model.touch(now) }
        self.online = online
        guard displayed else { return }
        step(at: time, now: now, roam: roam, idleDelay: idleDelay)
        updateCapsule(now: now)
    }

    private func step(at time: Double, now: Date, roam: Bool, idleDelay: Double) {
        let status = model.pose(at: now)
        let offline = !online && connected && preview == nil
        if offline {
            if away || !panel.isVisible {
                recall()
            } else if !motions.isEmpty {
                cancelMotion()
                panel.setFrameOrigin(clamped(panel.frame.origin, in: currentScreen().visibleFrame))
            }
        }
        let leaving = !connected && preview == nil
        if leaving {
            guard !away, panel.isVisible else { return }
            if !willExit { walkOut(at: time) }
        }
        let staySeated = !offline && !leaving && (preview ?? status).isInChair
        if away {
            guard staySeated else { return }
            recall()
        }
        if staySeated && !motions.isEmpty && !willEnter {
            cancelMotion(restoreFromExit: false)
        }
        updatePointer()
        if advanceDrag(at: time) || advanceThrow(at: time) {
            view.update(.lifted, at: time, facingLeft: false)
            return
        }
        if gravity && (!staySeated || fallingAfterDrop) && !holding && drag == nil && flight == nil && motions.isEmpty
            && advanceGravity(at: time) {
            view.update(.lifted, at: time, facingLeft: false)
            return
        }
        if staySeated && !fallingAfterDrop { fall = nil }
        let grounded = gravity && (flight?.motion.isGrounded == true ||
            panel.frame.minY <= currentScreen().frame.minY - SpriteView.groundBaseline * scale + 0.5)
        if let preview {
            view.update(preview, at: time, facingLeft: false, grounded: grounded)
            return
        }
        if offline {
            view.update(.offline, at: time, facingLeft: false, grounded: grounded)
            return
        }
        if holding {
            view.update(status, at: time, facingLeft: false)
            return
        }
        if let motion = motions.first {
            let elapsed = min(1, max(0, (time - motionStarted) / motion.duration))
            let progress = movementProgress(elapsed)
            let dx = motion.to.x - motion.from.x
            let dy = motion.to.y - motion.from.y
            panel.setFrameOrigin(NSPoint(x: motion.from.x + dx * progress, y: motion.from.y + dy * progress))
            view.update(motion.pose, at: time, facingLeft: motion.facingLeft,
                        reverseMotion: motion.pose == .climbing && dy < 0)
            if elapsed >= 1 {
                motions.removeFirst()
                motionStarted += motion.duration
                if motions.isEmpty {
                    if willExit {
                        away = true
                        panel.orderOut(nil)
                    }
                    willExit = false
                    willEnter = false
                    nextIdle = time + 24
                }
            }
            return
        }
        view.update(status, at: time, facingLeft: false, grounded: grounded)
        if flight == nil, now.timeIntervalSince(model.lastActivity) >= idleDelay, time >= nextIdle,
           !gravity || grounded,
           status == .standing || status == .tired {
            startIdle(at: time, roam: roam)
        }
    }

    private func cancelMotion(restoreFromExit: Bool = true) {
        if restoreFromExit && !away && !motions.isEmpty {
            if willEnter {
                panel.setFrameOrigin(home)
            } else if willExit {
                panel.setFrameOrigin(clamped(home, in: currentScreen().visibleFrame))
            }
        }
        motions.removeAll()
        willExit = false
        willEnter = false
        nextIdle = 0
    }

    private func resetHandling() {
        holding = false
        drag = nil
        flight = nil
        fall = nil
        dropVelocity = 0
        fallingAfterDrop = false
        view.dragVelocity = .zero
    }

    /// Walks from the current spot to the nearer side of the screen and leaves.
    private func walkOut(at time: Double) {
        cancelMotion(restoreFromExit: false)
        resetHandling()
        let start = panel.frame.origin
        home = clamped(start, in: currentScreen().visibleFrame)
        motionStarted = time
        willExit = true
        motions = exitMotions(from: start)
    }

    /// Walks in from the nearer side of the screen to `home`, or straight there if already on screen.
    private func walkIn() {
        let time = ProcessInfo.processInfo.systemUptime
        let onScreen = panel.isVisible && !away
        cancelMotion(restoreFromExit: false)
        resetHandling()
        model.touch(Date())
        let size = panel.frame.size
        let homeCenter = NSPoint(x: home.x + size.width / 2, y: home.y + size.height / 2)
        let screen = NSScreen.screens.first { $0.frame.contains(homeCenter) } ?? currentScreen()
        let target = clamped(home, in: screen.visibleFrame)
        let frame = screen.frame
        let left = target.x + size.width / 2 < frame.midX
        let bottom = frame.minY - 12 * scale
        let lowerEdge = NSPoint(x: left ? frame.minX - 30 * scale : frame.maxX - size.width + 30 * scale, y: bottom)
        let outside = NSPoint(x: left ? frame.minX - size.width - 3 : frame.maxX + 3, y: bottom)
        away = false
        home = target
        if onScreen {
            motions = [movement(panel.frame.origin, target, .walking)]
        } else {
            panel.setFrameOrigin(outside)
            motions = [movement(outside, lowerEdge, .walking), movement(lowerEdge, target, .walking)]
        }
        motionStarted = time
        willEnter = true
        if displayed { panel.orderFrontRegardless() }
    }

    private func movement(_ from: NSPoint, _ to: NSPoint, _ pose: Pose, speed: Double = 132,
                          climbingLeft: Bool = false) -> Movement {
        Movement(from: from, to: to, pose: pose,
                 duration: max(0.35, hypot(to.x - from.x, to.y - from.y) / (speed * scale)),
                 facingLeft: pose == .climbing ? climbingLeft : to.x < from.x)
    }

    private func exitMotions(from start: NSPoint) -> [Movement] {
        let screen = currentScreen().frame
        let width = panel.frame.width
        let left = start.x + width / 2 < screen.midX
        let bottom = screen.minY - 12 * scale
        let lowerEdge = NSPoint(x: left ? screen.minX - 30 * scale : screen.maxX - width + 30 * scale, y: bottom)
        let exitPoint = NSPoint(x: left ? screen.minX - width - 3 : screen.maxX + 3, y: bottom)
        return [movement(start, lowerEdge, .walking), movement(lowerEdge, exitPoint, .walking)]
    }

    private func usageValues(at now: Date) -> (fiveHours: Double?, weekly: Double?) {
        let current = usage.filter { $0.isCurrent(at: now) }
        return (current.first { $0.window == .fiveHours }?.remaining, current.first { $0.window == .weekly }?.remaining)
    }

    private func toggleCapsule() {
        if capsule.isShown {
            capsule.hide()
            return
        }
        let now = Date()
        let values = usageValues(at: now)
        capsule.show(fiveHours: values.fiveHours, weekly: values.weekly, details: bubbleDetails(at: now))
        updateCapsule(now: now)
    }

    private func bubbleDetails(at now: Date) -> PetDetails {
        let details: PetDetails
        if let preview {
            details = PetDetails(status: preview.title, output: nil)
        } else if !online {
            details = PetDetails(status: "网络已断开", output: nil)
        } else if !connected {
            details = PetDetails(status: "客户端已断开", output: nil)
        } else {
            details = model.details(at: now)
        }
        return PetDetails(status: "\(provider.title) · \(details.status)", output: details.output)
    }

    private func updateCapsule(now: Date) {
        guard capsule.isShown else { return }
        guard !away, panel.isVisible, !capsule.isExpired, let bounds = view.spriteBounds else {
            capsule.hide()
            return
        }
        let values = usageValues(at: now)
        capsule.update(fiveHours: values.fiveHours, weekly: values.weekly, details: bubbleDetails(at: now))
        let sprite = panel.convertToScreen(view.convert(bounds, to: nil))
        capsule.place(nextTo: sprite, within: currentScreen().visibleFrame)
    }

    private func movementProgress(_ elapsed: Double) -> Double {
        let ramp = 0.16
        let distance = 1 - ramp
        if elapsed < ramp { return elapsed * elapsed / (2 * ramp * distance) }
        let remaining = 1 - elapsed
        if remaining < ramp { return 1 - remaining * remaining / (2 * ramp * distance) }
        return (elapsed - ramp / 2) / distance
    }

    private func press(at pointer: NSPoint, time: Double) {
        if flight != nil { home = panel.frame.origin }
        resetHandling()
        holding = true
        model.touch(Date())
        cancelMotion(restoreFromExit: false)
        let origin = panel.frame.origin
        let offset = NSPoint(x: pointer.x - origin.x, y: pointer.y - origin.y)
        drag = Drag(grabOffset: offset, x: DampedSpring(position: origin.x), y: DampedSpring(position: origin.y),
                    target: origin, updatedAt: ProcessInfo.processInfo.systemUptime,
                    trajectory: DragTrajectory(at: pointer, time: time))
    }

    private func follow(_ pointer: NSPoint, time: Double) {
        guard var drag else { return }
        capsule.hide()
        if !drag.usesGripAnchor, let anchor = view.gripAnchor {
            drag.grabOffset = view.convert(anchor, to: nil)
            drag.usesGripAnchor = true
        }
        drag.target = NSPoint(x: pointer.x - drag.grabOffset.x, y: pointer.y - drag.grabOffset.y)
        drag.trajectory.record(pointer, at: time)
        self.drag = drag
    }

    private func drop(at pointer: NSPoint, time: Double) {
        holding = false
        model.touch(Date())
        guard view.didDrag, var released = drag else {
            let clicked = !view.didDrag
            drag = nil
            if clicked { toggleCapsule() }
            return
        }
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? currentScreen()
        let now = ProcessInfo.processInfo.systemUptime
        released.trajectory.record(pointer, at: time)
        if let velocity = released.trajectory.releaseVelocity(at: time) {
            flight = (ThrowMotion(position: panel.frame.origin, velocity: velocity, time: now), screen)
            drag = nil
            return
        }
        let offset = released.grabOffset
        let intended = NSPoint(x: pointer.x - offset.x, y: pointer.y - offset.y)
        if gravity {
            dropVelocity = min(0, drag?.y.velocity ?? 0)
            fallingAfterDrop = true
            drag = nil
            view.dragVelocity = .zero
            return
        }
        home = clamped(intended, in: screen.visibleFrame)
        drag?.target = home
        drag?.releasedAt = now
    }

    private func advanceThrow(at time: Double) -> Bool {
        guard var flight else { return false }
        let safe = flight.screen.visibleFrame
        let top = clamped(NSPoint(x: safe.maxX, y: safe.maxY), in: safe)
        let floor = (gravity ? flight.screen.frame.minY : safe.minY) - SpriteView.groundBaseline * scale
        let left = safe.minX - 24 * scale
        let bounds = NSRect(x: left, y: floor, width: top.x - left, height: max(0, top.y - floor))
        let settled = flight.motion.advance(to: time, within: bounds, gravity: gravity)
        panel.setFrameOrigin(flight.motion.position)
        let velocity = flight.motion.velocity
        let airborne = !settled && !flight.motion.isGrounded
        view.dragVelocity = airborne ? NSPoint(x: velocity.x / scale, y: velocity.y / scale) : .zero
        self.flight = settled ? nil : flight
        if settled {
            home = panel.frame.origin
            model.touch(Date())
        }
        return airborne
    }

    private func advanceDrag(at time: Double) -> Bool {
        guard var drag else { return false }
        guard view.didDrag || drag.releasedAt != nil else {
            self.drag?.updatedAt = time
            return false
        }
        let dt = max(0, time - drag.updatedAt)
        drag.x.advance(toward: drag.target.x, by: dt)
        drag.y.advance(toward: drag.target.y, by: dt)
        drag.updatedAt = time
        if drag.releasedAt != nil && drag.x.hasSettled(at: drag.target.x) && drag.y.hasSettled(at: drag.target.y) {
            panel.setFrameOrigin(drag.target)
            self.drag = nil
            view.dragVelocity = .zero
            return false
        }
        panel.setFrameOrigin(NSPoint(x: drag.x.position, y: drag.y.position))
        view.dragVelocity = NSPoint(x: drag.x.velocity / scale, y: drag.y.velocity / scale)
        self.drag = drag
        return drag.releasedAt.map { time - $0 < 0.10 } ?? true
    }

    private func advanceGravity(at time: Double) -> Bool {
        let screen = currentScreen().frame
        let origin = panel.frame.origin
        let floor = screen.minY - SpriteView.groundBaseline * scale
        if origin.y <= floor + 0.5 {
            fall = nil
            dropVelocity = 0
            fallingAfterDrop = false
            if abs(origin.y - floor) > 0.5 {
                panel.setFrameOrigin(NSPoint(x: origin.x, y: floor))
            }
            home = panel.frame.origin
            return false
        }
        if fall == nil {
            if let spriteBounds = view.spriteBounds {
                let sprite = panel.convertToScreen(view.convert(spriteBounds, to: nil))
                guard sprite.minX > screen.minX + 1, sprite.maxX < screen.maxX - 1,
                      sprite.maxY < screen.maxY - 1 else {
                    dropVelocity = 0
                    fallingAfterDrop = false
                    return false
                }
            }
            fall = (Double(origin.y), max(-1100, dropVelocity), time)
            dropVelocity = 0
        }
        guard var step = fall else { return false }
        let dt = min(0.05, max(0, time - step.updatedAt))
        let velocity = max(-1100, step.velocity - 1700 * dt)
        step.y = max(floor, step.y + (step.velocity + velocity) * 0.5 * dt)
        step.velocity = velocity
        step.updatedAt = time
        panel.setFrameOrigin(NSPoint(x: origin.x, y: step.y))
        if step.y == floor {
            fall = nil
            fallingAfterDrop = false
            home = panel.frame.origin
            return false
        }
        fall = step
        return true
    }

    private func updatePointer() {
        if holding {
            panel.ignoresMouseEvents = false
            return
        }
        let location = view.convert(panel.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        panel.ignoresMouseEvents = !view.acceptsPointer(at: location)
    }

    private func currentScreen() -> NSScreen {
        if let screen = panel.screen { return screen }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func clamped(_ point: NSPoint, in rect: NSRect) -> NSPoint {
        NSPoint(x: min(max(point.x, rect.minX - 24 * scale), max(rect.minX, rect.maxX - panel.frame.width + 24 * scale)),
                y: min(max(point.y, rect.minY - 12 * scale), max(rect.minY, rect.maxY - panel.frame.height + 12 * scale)))
    }

    private func startIdle(at time: Double, roam: Bool) {
        let screen = currentScreen().frame
        let start = panel.frame.origin
        let width = panel.frame.width
        let height = panel.frame.height
        let left = start.x + width / 2 < screen.midX
        let edge = left ? screen.minX - 30 * scale : screen.maxX - width + 30 * scale
        let bottom = screen.minY - 12 * scale
        let top = screen.maxY - height + 9 * scale
        let mode = roam ? Int.random(in: 0...3) : 0
        motionStarted = time
        willExit = mode == 0
        func movement(_ from: NSPoint, _ to: NSPoint, _ pose: Pose, speed: Double = 132) -> Movement {
            self.movement(from, to, pose, speed: speed, climbingLeft: left)
        }
        let lowerEdge = NSPoint(x: edge, y: bottom)
        let upperEdge = NSPoint(x: edge, y: top)
        switch mode {
        case 0:
            home = clamped(start, in: currentScreen().visibleFrame)
            motions = exitMotions(from: start)
        case 1:
            let first = NSPoint(x: start.x, y: bottom)
            let last = NSPoint(x: left ? min(screen.maxX - width, start.x + 290) : max(screen.minX, start.x - 290), y: bottom)
            motions = gravity ? [movement(first, last, .walking)]
                              : [movement(start, first, .walking), movement(first, last, .walking)]
        case 2:
            let high = NSPoint(x: edge, y: min(top, bottom + 310))
            motions = [movement(start, lowerEdge, .walking), movement(lowerEdge, high, .climbing, speed: 86),
                       movement(high, lowerEdge, .climbing, speed: 86)]
        default:
            let hang = Movement(from: upperEdge, to: upperEdge, pose: .hanging, duration: 5, facingLeft: left)
            motions = [movement(start, lowerEdge, .walking), movement(lowerEdge, upperEdge, .climbing, speed: 96),
                       hang, movement(upperEdge, lowerEdge, .climbing, speed: 96)]
        }
    }
}
