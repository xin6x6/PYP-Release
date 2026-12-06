import AppKit
import ImageIO

struct SpriteArtwork {
    private let directory: URL?
    private let medallion: CGImage?
    private let placements: [String: [[Double]]]

    init(provider: Provider) {
        let bundle = Bundle.main.url(forResource: "PYP_PYP", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? .module
        let assets = bundle.resourceURL?.appendingPathComponent("Assets")
        directory = assets?.appendingPathComponent(provider == .codex ? Provider.chatgpt.title : provider.title)
        if provider == .codex, let custom = assets?.appendingPathComponent(provider.title) {
            let fullMedallion = Self.load(custom.appendingPathComponent("medallion.png"))
            medallion = fullMedallion?.cropping(to: CGRect(x: 36, y: 34, width: 181, height: 184))
            let data = try? Data(contentsOf: custom.appendingPathComponent("placements.json"))
            placements = data.flatMap { try? JSONDecoder().decode([String: [[Double]]].self, from: $0) } ?? [:]
        } else {
            medallion = nil
            placements = [:]
        }
    }

    var hasOverlay: Bool { medallion != nil }

    private func url(for name: String) -> URL? {
        directory?.appendingPathComponent(name).appendingPathExtension("png")
    }

    func source(named name: String) -> CGImage? {
        url(for: name).flatMap(Self.load)
    }

    func image(named name: String, mirroredBadge: Bool = false) -> CGImage? {
        source(named: name).map { decorate($0, frame: name, mirroredBadge: mirroredBadge) }
    }

    func decorate(_ source: CGImage, frame: String, mirroredBadge: Bool = false) -> CGImage {
        guard let medallion, let regions = placements[frame],
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return source }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        context.interpolationQuality = .high
        // Each placement is [centerX, centerY, width, height, rotationDegrees?] on a 200 × 200 grid from the top left.
        let xScale = Double(source.width) / 200
        let yScale = Double(source.height) / 200
        for region in regions where region.count == 4 || region.count == 5 {
            let width = region[2] * xScale
            let height = region[3] * yScale
            context.saveGState()
            context.translateBy(x: region[0] * xScale, y: Double(source.height) - region[1] * yScale)
            if mirroredBadge { context.scaleBy(x: -1, y: 1) }
            if region.count == 5 { context.rotate(by: -region[4] * .pi / 180) }
            context.draw(medallion, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            context.restoreGState()
        }
        return context.makeImage() ?? source
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// The PNGs carry no color profile. Tagging them sRGB to match the pet windows lets Core Graphics draw them
    /// without color-converting every pixel on every frame.
    private static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return image.copy(colorSpace: sRGB) ?? image
    }
}
