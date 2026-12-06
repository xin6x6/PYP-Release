import AppKit
import SwiftUI

final class LeakWarning {
    private var panel: NSPanel?
    private var current: (region: LeakRegion, providers: [Provider], sources: Set<LeakSource>)?

    func update(from monitor: LeakMonitor) {
        guard monitor.enabled, let region = monitor.region, !monitor.matches.isEmpty,
              !monitor.restrictedProviders.isEmpty, let screen = NSScreen.screens.first else {
            panel?.orderOut(nil)
            return
        }
        let providers = Provider.allCases.filter(monitor.restrictedProviders.contains)
        let sources = monitor.matches
        let warning = panel ?? makePanel()
        if current?.region != region || current?.providers != providers || current?.sources != sources {
            let view = LeakWarningView(region: region, providers: providers, sources: sources)
            let hosted = NSHostingView(rootView: view)
            warning.contentView = hosted
            warning.setContentSize(hosted.fittingSize)
            current = (region, providers, sources)
        }
        let location = monitor.placement.origin(for: warning.frame.size, in: screen.visibleFrame)
        warning.setFrameOrigin(location)
        if !warning.isVisible { warning.orderFrontRegardless() }
    }

    private func makePanel() -> NSPanel {
        let warning = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
        warning.title = "PYP · 网络泄漏提示"
        warning.isOpaque = false
        warning.backgroundColor = .clear
        warning.hasShadow = true
        warning.ignoresMouseEvents = true
        warning.hidesOnDeactivate = false
        warning.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        warning.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel = warning
        return warning
    }
}

private struct LeakWarningView: View {
    let region: LeakRegion
    let providers: [Provider]
    let sources: Set<LeakSource>

    private var cause: String {
        LeakSource.allCases.filter(sources.contains).map(\.rawValue).joined(separator: " / ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 3) {
                Text(sources.contains(.ip) ? "严禁访问" : "系统 DNS 风险")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Text(sources.contains(.ip) ? "\(cause) · \(region.title) · 地区不可用" :
                     "探测到\(region.title)的解析器 · AI 路径未确认")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.74))
            }
            HStack(alignment: .top, spacing: 9) {
                ForEach(providers, id: \.self) { provider in
                    VStack(spacing: 5) {
                        ZStack(alignment: .bottomTrailing) {
                            RoundedRectangle(cornerRadius: 11).fill(.white.opacity(0.09))
                            if let head = Self.heads[provider] {
                                Image(nsImage: head).resizable().scaledToFit().padding(4)
                            } else {
                                Image(systemName: "pawprint.fill").font(.title2).frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .black))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(Color(red: 0.86, green: 0.17, blue: 0.21), in: Circle())
                                .padding(2)
                        }
                        .frame(width: 53, height: 50)
                        Text(provider.title).font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86)).lineLimit(1)
                    }
                    .accessibilityLabel("\(provider.title)，该地区不可用")
                }
            }
        }
        .padding(12)
        .background(Color(red: 0.15, green: 0.10, blue: 0.12).opacity(0.97), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color(red: 0.92, green: 0.30, blue: 0.35).opacity(0.65)))
        .fixedSize()
    }

    private static let heads: [Provider: NSImage] = {
        var images: [Provider: NSImage] = [:]
        for provider in Provider.allCases {
            guard let image = SpriteArtwork(provider: provider).image(named: "offline") else { continue }
            let width = CGFloat(image.width)
            let height = CGFloat(image.height)
            let crop = CGRect(x: width * 0.12, y: 0, width: width * 0.76, height: height * 0.61).integral
            if let head = image.cropping(to: crop) {
                images[provider] = NSImage(cgImage: head, size: NSSize(width: head.width, height: head.height))
            }
        }
        return images
    }()
}
