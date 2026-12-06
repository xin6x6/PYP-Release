import AppKit
import Network

final class PYPApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let network = NWPathMonitor()
    private let codex = CodexActivity()
    private let desktop = DesktopActivity()
    private lazy var leaks = LeakMonitor()
    private let leakWarning = LeakWarning()
    private let killSwitch = KillSwitchController()
    private var preferences: SettingsWindow?
    private var windows: [Provider: PetWindow] = [:]
    private var statusItem: NSStatusItem?
    private let internet = InternetReachability()
    private var nextDesktopScan = 0.0
    private var timer: Timer?
    private var visible: Set<Provider> = []
    private var hidden: Set<Provider> = []
    private var roaming = true
    private var gravity = false
    private var desktopMonitoring = false
    private var idleDelay = 300.0
    private var petScale = 1.0
    private var quotas: [Provider: UsageReading] = [:]
    private var connected: Set<Provider> = []
    private var lastSeen: [Provider: Double] = [:]
    private var nextConnectionCheck = 0.0
    /// How long a client may be missing before its pet walks away. Absorbs app restarts.
    private let disconnectGrace = 5.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [
            "roaming": true,
            "idleDelay": 300.0,
            "visiblePets": [Provider.codex.rawValue],
            "petScale": 1.0,
            "desktopMonitoring": true,
            "leakDetection": false
        ])
        roaming = defaults.bool(forKey: "roaming")
        gravity = defaults.bool(forKey: "gravity")
        desktopMonitoring = defaults.bool(forKey: "desktopMonitoring")
        idleDelay = defaults.double(forKey: "idleDelay")
        petScale = min(1.8, max(0.5, defaults.double(forKey: "petScale")))
        visible = Set((defaults.stringArray(forKey: "visiblePets") ?? []).compactMap(Provider.init(rawValue:)))
        hidden = Set((defaults.stringArray(forKey: "hiddenPets") ?? []).compactMap(Provider.init(rawValue:)))

        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "PYP")
        status.button?.toolTip = "PYP · Pet Your Pet"
        statusItem = status
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        menuNeedsUpdate(menu)
        if desktopMonitoring {
            DesktopActivity.requestPermission()
        }

        refreshConnections(at: ProcessInfo.processInfo.systemUptime)
        for provider in Provider.allCases where visible.contains(provider) {
            pet(for: provider).show()
        }
        codex.onEvent = { [weak self] in self?.receive($0) }
        codex.start()
        desktop.onEvent = { [weak self] in self?.receive($0) }

        leaks.onChange = { [weak self] in
            guard let self else { return }
            self.leakWarning.update(from: self.leaks)
        }
        network.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let link = InternetReachability.Path(ipv4: available && path.supportsIPv4,
                                                 ipv6: available && path.supportsIPv6)
            let interfaces = path.availableInterfaces.map(\.name).sorted()
            DispatchQueue.main.async {
                self?.internet.pathChanged(link)
                self?.leaks.networkChanged(ipv4: link.ipv4, ipv6: link.ipv6, interfaces: interfaces)
            }
        }
        network.start(queue: DispatchQueue(label: "pyp.network", qos: .utility))

        scheduleTimer(interval: Self.smoothFrame)

        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 2),
           let provider = Provider(rawValue: arguments[index + 1]), let pose = Pose(rawValue: arguments[index + 2]) {
            visible.insert(provider)
            pet(for: provider).show()
            pet(for: provider).preview(pose)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        network.cancel()
        internet.stop()
        leaks.stop()
        timer?.invalidate()
    }

    private static let smoothFrame = 1.0 / 60
    private static let restingFrame = 1.0 / 20
    private var frameInterval = 0.0

    private func scheduleTimer(interval: Double) {
        timer?.invalidate()
        frameInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = interval * 0.2
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        let time = ProcessInfo.processInfo.systemUptime
        let now = Date()
        leaks.poll(at: time)
        internet.poll(at: time)
        if time >= nextConnectionCheck {
            refreshConnections(at: time)
            nextConnectionCheck = time + 2
        }
        if desktopMonitoring && time >= nextDesktopScan {
            desktop.scan(skipping: hidden)
            // Reading another app's accessibility tree costs both processes CPU. Poll faster only while it matters.
            nextDesktopScan = time + (desktop.isBusy ? 1.0 : 2.0)
        }
        var smooth = false
        for provider in visible {
            guard let window = windows[provider] else { continue }
            window.update(at: time, now: now, online: internet.online, roam: roaming, idleDelay: idleDelay)
            smooth = smooth || window.needsSmoothFrames
        }
        let interval = smooth ? Self.smoothFrame : Self.restingFrame
        if interval != frameInterval { scheduleTimer(interval: interval) }
    }

    private func pet(for provider: Provider) -> PetWindow {
        if let window = windows[provider] { return window }
        let offset = Provider.allCases.firstIndex(of: provider) ?? 0
        let window = PetWindow(provider: provider, offset: offset, scale: petScale) { [weak self] provider, event, view in
            guard let self else { return }
            NSMenu.popUpContextMenu(self.characterMenu(for: provider), with: event, for: view)
        }
        window.setManualQuota(defaults.object(forKey: quotaKey(for: provider)) as? Double)
        window.setConnected(connected.contains(provider))
        window.setGravity(gravity)
        windows[provider] = window
        return window
    }

    private func refreshConnections(at time: Double) {
        for provider in ConnectionMonitor.connectedProviders() {
            lastSeen[provider] = time
        }
        let current = Set(Provider.allCases.filter { provider in
            lastSeen[provider].map { time - $0 < disconnectGrace } ?? false
        })
        guard current != connected else { return }
        let joined = current.subtracting(connected)
        let left = connected.subtracting(current)
        connected = current
        for provider in left {
            windows[provider]?.setConnected(false)
        }
        for provider in Provider.allCases where joined.contains(provider) {
            let pet = pet(for: provider)
            pet.setConnected(true)
            if !visible.contains(provider) && !hidden.contains(provider) {
                visible.insert(provider)
                pet.show()
            }
        }
    }

    private func receive(_ event: PetEvent) {
        if event.activity == .quota {
            if let remaining = event.remaining, let window = event.quotaWindow {
                quotas[event.provider] = UsageReading(window: window, remaining: remaining, resetsAt: event.quotaResetsAt)
            } else {
                quotas[event.provider] = nil
            }
        }
        let pet = pet(for: event.provider)
        if event.activity == .quota { pet.setUsage(event.readings) }
        pet.receive(event)
        if event.activity.pose != nil, connected.contains(event.provider),
           !visible.contains(event.provider), !hidden.contains(event.provider) {
            visible.insert(event.provider)
            pet.show()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let heading = NSMenuItem(title: "PYP · Pet Your Pet", action: nil, keyEquivalent: "")
        menu.addItem(heading)
        for provider in Provider.allCases {
            let item = NSMenuItem(title: provider.title, action: nil, keyEquivalent: "")
            item.submenu = characterMenu(for: provider)
            item.state = visible.contains(provider) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let size = NSMenuItem(title: "桌宠大小 · \(Int((petScale * 100).rounded()))%", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let sliderItem = NSMenuItem()
        let sliderView = NSView(frame: NSRect(x: 0, y: 0, width: 218, height: 42))
        let slider = NSSlider(value: petScale, minValue: 0.5, maxValue: 1.8,
                              target: self, action: #selector(changeScale(_:)))
        slider.frame = NSRect(x: 15, y: 8, width: 133, height: 26)
        slider.isContinuous = true
        slider.setAccessibilityLabel("桌宠缩放比例")
        let value = NSTextField(labelWithString: "\(Int((petScale * 100).rounded()))%")
        value.frame = NSRect(x: 155, y: 12, width: 48, height: 17)
        value.alignment = .right
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        sliderView.addSubview(slider)
        sliderView.addSubview(value)
        sliderItem.view = sliderView
        sizeMenu.addItem(sliderItem)
        add("恢复为 100%", to: sizeMenu, action: #selector(resetScale(_:)))
        size.submenu = sizeMenu
        menu.addItem(size)
        let gravityItem = add("开启重力", to: menu, action: #selector(toggleGravity(_:)))
        gravityItem.state = gravity ? .on : .off
        let roamingItem = add("随机走动、攀爬和倒挂", to: menu, action: #selector(toggleRoaming(_:)))
        roamingItem.state = roaming ? .on : .off
        let idle = NSMenuItem(title: "闲置多久后离开", action: nil, keyEquivalent: "")
        idle.submenu = NSMenu()
        for (title, delay) in [("30 秒", 30), ("2 分钟", 120), ("5 分钟", 300), ("15 分钟", 900)] {
            let item = add(title, to: idle.submenu!, action: #selector(setIdleDelay(_:)), represented: delay)
            item.state = idleDelay == Double(delay) ? .on : .off
        }
        menu.addItem(idle)
        let monitoringTitle = desktopMonitoring && !DesktopActivity.isTrusted ? "监测桌面客户端（需要辅助功能权限）" : "监测桌面客户端"
        let monitoringItem = add(monitoringTitle, to: menu, action: #selector(toggleDesktopMonitoring(_:)))
        monitoringItem.state = desktopMonitoring ? .on : .off
        if desktopMonitoring && !DesktopActivity.isTrusted {
            add("打开辅助功能设置…", to: menu, action: #selector(openAccessibilitySettings(_:)))
            add("已授权仍无效？重置授权并重新申请", to: menu, action: #selector(resetAccessibility(_:)))
        }
        menu.addItem(.separator())
        add("设置…", to: menu, action: #selector(openSettings(_:))).keyEquivalent = ","
        add("退出 PYP", to: menu, action: #selector(quit(_:))).keyEquivalent = "q"
    }

    private func characterMenu(for provider: Provider) -> NSMenu {
        let menu = NSMenu(title: provider.title)
        let isConnected = connected.contains(provider)
        let status: String
        if !isConnected {
            status = "连接状态 · 未连接（桌宠已离开屏幕）"
        } else if provider != .claude {
            status = "连接状态 · 已连接"
        } else if !desktopMonitoring {
            status = "连接状态 · 桌面监测未开启"
        } else if !DesktopActivity.isTrusted {
            status = "连接状态 · 需要辅助功能权限"
        } else {
            status = desktop.claudeConnection.title
        }
        menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        let shown = visible.contains(provider)
        add(shown ? "隐藏桌宠" : "显示桌宠", to: menu, action: #selector(togglePet(_:)), represented: provider.rawValue)
        if shown && isConnected {
            add("召回桌宠", to: menu, action: #selector(recallPet(_:)), represented: provider.rawValue)
        }

        let previews = NSMenuItem(title: "预览动作", action: nil, keyEquivalent: "")
        let previewMenu = NSMenu()
        add("跟随 AI 状态", to: previewMenu, action: #selector(changePreview(_:)), represented: [provider.rawValue])
        previewMenu.addItem(.separator())
        for pose in Pose.allCases {
            add(pose.title, to: previewMenu, action: #selector(changePreview(_:)), represented: [provider.rawValue, pose.rawValue])
        }
        previews.submenu = previewMenu
        menu.addItem(previews)

        let quota = NSMenuItem(title: "剩余额度", action: nil, keyEquivalent: "")
        let quotaMenu = NSMenu()
        let override = defaults.object(forKey: quotaKey(for: provider)) as? Double
        let automaticTitle: String
        if let reading = quotas[provider] {
            let remaining = (reading.remaining / 100).formatted(.percent.precision(.fractionLength(0...2)))
            automaticTitle = "自动 · \(reading.window.title)剩余 \(remaining)"
        } else {
            switch provider {
            case .codex: automaticTitle = "自动 · 等待 Codex 额度"
            case .claude: automaticTitle = "自动 · 等待 Claude 显示额度"
            default: automaticTitle = "未指定"
            }
        }
        let automatic = add(automaticTitle, to: quotaMenu,
                            action: #selector(changeQuota(_:)), represented: [provider.rawValue])
        automatic.state = override == nil ? .on : .off
        for remaining in [100, 40, 15, 0] {
            let item = add("\(remaining)%", to: quotaMenu, action: #selector(changeQuota(_:)),
                           represented: [provider.rawValue, String(remaining)])
            item.state = override == Double(remaining) ? .on : .off
        }
        quota.submenu = quotaMenu
        menu.addItem(quota)
        return menu
    }

    @discardableResult
    private func add(_ title: String, to menu: NSMenu, action: Selector, represented: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = represented
        menu.addItem(item)
        return item
    }

    private func quotaKey(for provider: Provider) -> String { "manualQuota." + provider.rawValue }

    private func saveVisibility() {
        defaults.set(visible.map(\.rawValue).sorted(), forKey: "visiblePets")
        defaults.set(hidden.map(\.rawValue).sorted(), forKey: "hiddenPets")
    }

    @objc private func togglePet(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let provider = Provider(rawValue: value) else { return }
        if visible.remove(provider) != nil {
            hidden.insert(provider)
            pet(for: provider).hide()
        } else {
            hidden.remove(provider)
            visible.insert(provider)
            pet(for: provider).show()
        }
        saveVisibility()
    }

    @objc private func recallPet(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let provider = Provider(rawValue: value) else { return }
        pet(for: provider).recall()
    }

    @objc private func changePreview(_ item: NSMenuItem) {
        guard let values = item.representedObject as? [String], let name = values.first,
              let provider = Provider(rawValue: name) else { return }
        let pose = values.dropFirst().first.flatMap(Pose.init(rawValue:))
        let window = pet(for: provider)
        if pose != nil && !visible.contains(provider) {
            visible.insert(provider)
            window.show()
        }
        window.preview(pose)
    }

    @objc private func changeQuota(_ item: NSMenuItem) {
        guard let values = item.representedObject as? [String], let name = values.first,
              let provider = Provider(rawValue: name) else { return }
        let remaining = values.dropFirst().first.flatMap { Double($0) }
        if let remaining {
            defaults.set(remaining, forKey: quotaKey(for: provider))
        } else {
            defaults.removeObject(forKey: quotaKey(for: provider))
        }
        pet(for: provider).setManualQuota(remaining)
    }

    private func applyScale(_ scale: Double) {
        petScale = scale
        defaults.set(scale, forKey: "petScale")
        windows.values.forEach { $0.setScale(scale) }
    }

    @objc private func changeScale(_ slider: NSSlider) {
        let percent = Int((slider.doubleValue * 100).rounded())
        applyScale(Double(percent) / 100)
        let label = slider.superview?.subviews.compactMap { $0 as? NSTextField }.first
        label?.stringValue = "\(percent)%"
    }

    @objc private func resetScale(_ item: NSMenuItem) {
        applyScale(1)
    }

    @objc private func toggleRoaming(_ item: NSMenuItem) {
        roaming.toggle()
        defaults.set(roaming, forKey: "roaming")
        if !roaming { windows.values.forEach { $0.stopRoaming() } }
    }

    @objc private func toggleGravity(_ item: NSMenuItem) {
        gravity.toggle()
        defaults.set(gravity, forKey: "gravity")
        windows.values.forEach { $0.setGravity(gravity) }
    }

    @objc private func setIdleDelay(_ item: NSMenuItem) {
        guard let delay = item.representedObject as? Int else { return }
        idleDelay = Double(delay)
        defaults.set(idleDelay, forKey: "idleDelay")
    }

    @objc private func toggleDesktopMonitoring(_ item: NSMenuItem) {
        desktopMonitoring.toggle()
        defaults.set(desktopMonitoring, forKey: "desktopMonitoring")
        if desktopMonitoring {
            DesktopActivity.requestPermission()
        } else {
            desktop.clear()
        }
    }

    @objc private func openAccessibilitySettings(_ item: NSMenuItem) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func resetAccessibility(_ item: NSMenuItem) {
        if !DesktopActivity.resetPermission() {
            openAccessibilitySettings(item)
        }
    }

    private var petSettings: PetSettings {
        let manualQuotas = Provider.allCases.reduce(into: [Provider: Double]()) { values, provider in
            values[provider] = defaults.object(forKey: quotaKey(for: provider)) as? Double
        }
        return PetSettings(scale: petScale, roaming: roaming, gravity: gravity,
                           idle: Int(idleDelay), monitoring: desktopMonitoring,
                           trusted: DesktopActivity.isTrusted, visible: visible, quotas: manualQuotas)
    }

    @objc private func openSettings(_ item: NSMenuItem) {
        if preferences == nil {
            preferences = SettingsWindow(pets: petSettings, leaks: leaks, internet: internet, killSwitch: killSwitch,
                                         change: { [weak self] in self?.changeSetting($0) },
                                         openAccessibility: { [weak self] in self?.openAccessibilitySettings(item) })
        }
        preferences?.state.pets = petSettings
        preferences?.present()
    }

    private func changeSetting(_ setting: PetSetting) {
        let item = NSMenuItem()
        switch setting {
        case .scale(let value): applyScale(value)
        case .roaming(let value):
            if value != roaming { toggleRoaming(item) }
        case .gravity(let value):
            if value != gravity { toggleGravity(item) }
        case .idle(let value):
            item.representedObject = value
            setIdleDelay(item)
        case .monitoring(let value):
            if value != desktopMonitoring { toggleDesktopMonitoring(item) }
        case .visible(let provider, let value):
            if value != visible.contains(provider) {
                item.representedObject = provider.rawValue
                togglePet(item)
            }
        case .quota(let provider, let value):
            item.representedObject = [provider.rawValue, value.map { String($0) } ?? "auto"]
            changeQuota(item)
        }
        preferences?.state.pets = petSettings
    }

    @objc private func quit(_ item: NSMenuItem) { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = PYPApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
