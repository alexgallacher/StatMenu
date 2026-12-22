import AppKit
import SwiftUI

/// What a status item shows: every enabled module side by side, or a single module.
enum ItemContent: Hashable {
    case combined
    case single(Module)
}

/// A menu bar item as a view, for previews. The menu bar itself uses `MenuBarImage` directly.
struct MenuBarItemView: View {
    let content: ItemContent
    let store: SystemStore
    let settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(nsImage: MenuBarImage.make(Self.model(content: content, store: store, settings: settings),
                                         appearance: NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)))
    }

    /// Everything the item draws, as plain values. `StatusItemController` compares it between ticks to skip
    /// redrawing an item whose content hasn't changed.
    struct Model: Equatable {
        struct Cell: Hashable {
            let module: Module
            let label: String
            let value: String
            var tone: Theme.Tone = .normal
            /// Wide enough for "100%" (32.2 pt in Inter 11 Medium).
            var width: CGFloat = 33
            var sparkline: [Double]?
        }
        let cells: [Cell]
        let showLabels: Bool
        /// The readings as numbers, for judging how big a change is: percentages, degrees, watts, and rates on a
        /// log scale where 5 units is roughly a 1.5× change.
        let levels: [Double]

        /// Only what is drawn counts.
        static func == (a: Model, b: Model) -> Bool { a.cells == b.cells && a.showLabels == b.showLabels }
    }

    static func model(content: ItemContent, store: SystemStore, settings: AppSettings) -> Model {
        let modules: [Module] = switch content {
        case .combined: settings.enabledModules
        case .single(let m): [m]
        }
        let cells = modules.map { module -> Model.Cell in
            switch module {
            case .cpu:
                Model.Cell(module: .cpu, label: "CPU", value: Fmt.percent(store.cpu.total), tone: Theme.levelTone(store.cpu.total),
                           sparkline: settings.showGraphs ? trace(zip(store.cpuUser.tail(16), store.cpuSystem.tail(16)).map(+)) : nil)
            case .gpu:
                Model.Cell(module: .gpu, label: "GPU", value: Fmt.percent(store.gpu.utilization),
                           sparkline: settings.showGraphs ? trace(store.gpuHistory.tail(16)) : nil)
            case .memory:
                Model.Cell(module: .memory, label: "MEM", value: Fmt.percent(store.memory.usage),
                           tone: Theme.pressureTone(store.memory.pressureLevel))
            case .disk:
                Model.Cell(module: .disk, label: "DISK", value: Fmt.percent(store.disk.root?.usage ?? 0))
            case .network:
                // Same pattern as every other item: dot + small label (upload) over the main value (download).
                Model.Cell(module: .network, label: "↑ " + Fmt.compactRate(store.network.upRate),
                           value: "↓ " + Fmt.compactRate(store.network.downRate), width: 42)
            case .sensors:
                Model.Cell(module: .sensors, label: "TEMP", value: Fmt.temperature(store.sensors.cpu, fahrenheit: settings.useFahrenheit),
                           tone: Theme.heatTone(store.sensors.cpu), width: 28)
            case .battery:
                Model.Cell(module: .battery, label: "PWR",
                           value: store.battery.present ? Fmt.percent(store.battery.percent)
                               : store.sensors.systemPower.map { "\(Int($0.rounded()))W" } ?? "—")
            }
        }
        func rateLevel(_ bytesPerSecond: Double) -> Double { (8 * log2(1 + max(0, bytesPerSecond) / 50_000)).rounded() }
        let levels = modules.flatMap { module -> [Double] in
            switch module {
            case .cpu: [(store.cpu.total * 100).rounded()]
            case .gpu: [(store.gpu.utilization * 100).rounded()]
            case .memory: [(store.memory.usage * 100).rounded()]
            case .disk: [((store.disk.root?.usage ?? 0) * 100).rounded()]
            case .network: [rateLevel(store.network.downRate), rateLevel(store.network.upRate)]
            case .sensors: [(store.sensors.cpu ?? 0).rounded()]
            case .battery: [store.battery.present ? (store.battery.percent * 100).rounded() : (store.sensors.systemPower ?? 0).rounded()]
            }
        }
        return Model(cells: cells, showLabels: settings.showLabels, levels: levels)
    }

    /// Clamps to 0...1 and rounds to a quarter point of height, so a trace that wouldn't visibly move
    /// compares equal and isn't redrawn.
    private static func trace(_ values: [Double]) -> [Double] {
        values.map { (min(max($0, 0), 1) * 44).rounded() / 44 }
    }
}

/// Draws a menu bar item with Core Text. This runs on nearly every tick, so it avoids SwiftUI: laying out and
/// rasterising a view hierarchy twice (light and dark) was a large part of the app's idle cost.
enum MenuBarImage {
    private static let height: CGFloat = 22
    private static let inset: CGFloat = 3
    private static let spacing: CGFloat = 8
    private static let traceSize = CGSize(width: 24, height: 14)
    private static let traceGap: CGFloat = 5
    private static let labelFont = Typo.nsInter(7, weight: 600)
    private static let valueFont = Typo.nsInter(11, weight: 500)
    private static let valueFontAlone = Typo.nsInter(12, weight: 500)

    /// The image draws itself when needed, in the appearance of wherever it's shown: each menu bar copy (one
    /// per display) can be light or dark. `appearance` overrides that.
    static func make(_ model: MenuBarItemView.Model, appearance: NSAppearance? = nil) -> NSImage {
        let cells = model.cells.reduce(0) { $0 + $1.width + ($1.sparkline == nil ? 0 : traceSize.width + traceGap) }
        let width = inset * 2 + cells + spacing * CGFloat(max(model.cells.count - 1, 0))
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            if let appearance {
                appearance.performAsCurrentDrawingAppearance { draw(model, in: ctx) }
            } else {
                draw(model, in: ctx)
            }
            return true
        }
    }

    /// Origin is at the bottom left. Colours are resolved here, for the current drawing appearance.
    private static func draw(_ model: MenuBarItemView.Model, in ctx: CGContext) {
        ctx.textMatrix = .identity
        var x = inset
        for cell in model.cells {
            let hue = cell.module.nsHue.cgColor
            if let values = cell.sparkline {
                drawTrace(values, x: x, hue: hue, in: ctx)
                x += traceSize.width + traceGap
            }
            let color = cell.tone.nsColor.cgColor
            if model.showLabels {
                // Label above value, overlapping by 1.5 pt, centred together.
                let labelHeight = labelFont.ascender - labelFont.descender
                let valueHeight = valueFont.ascender - valueFont.descender
                let top = height - (height - (labelHeight + valueHeight - 1.5)) / 2
                let dot = CGRect(x: x, y: snap(top - labelHeight / 2 - 2), width: 4, height: 4)
                ctx.setFillColor(hue)
                ctx.fillEllipse(in: dot)
                let ink = Theme.nsInk.cgColor
                drawText(cell.label, font: labelFont, color: ink.copy(alpha: 0.6) ?? ink, tracking: 0.3,
                         x: x + 7, baseline: top - labelFont.ascender, in: ctx)
                drawText(cell.value, font: valueFont, color: color,
                         x: x, baseline: top - labelHeight + 1.5 - valueFont.ascender, in: ctx)
            } else {
                let font = valueFontAlone
                drawText(cell.value, font: font, color: color,
                         x: x, baseline: (height - font.ascender - font.descender) / 2, in: ctx)
            }
            x += cell.width + spacing
        }
    }

    private static func drawText(_ text: String, font: NSFont, color: CGColor, tracking: CGFloat = 0,
                                 x: CGFloat, baseline: CGFloat, in ctx: CGContext) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font,
            .kern: tracking,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]))
        ctx.textPosition = CGPoint(x: x, y: snap(baseline))
        CTLineDraw(line, ctx)
    }

    /// A small line with a dot at its newest end, like the dropdown graphs. `values` are 0...1.
    private static func drawTrace(_ values: [Double], x: CGFloat, hue: CGColor, in ctx: CGContext) {
        guard values.count > 1 else { return }
        let bottom = (height - traceSize.height) / 2 + 1.5
        let points = values.enumerated().map { i, value in
            CGPoint(x: x + (traceSize.width - 3) * CGFloat(i) / CGFloat(values.count - 1),
                    y: bottom + (traceSize.height - 3) * CGFloat(value))
        }
        ctx.setStrokeColor(hue)
        ctx.setLineWidth(1.2)
        ctx.setLineJoin(.round)
        ctx.addLines(between: points)
        ctx.strokePath()
        let end = points[points.count - 1]
        ctx.setFillColor(hue)
        ctx.fillEllipse(in: CGRect(x: end.x - 1.75, y: end.y - 1.75, width: 3.5, height: 3.5))
    }

    /// Rounds to a half point, a whole pixel on Retina displays, so text stays crisp.
    private static func snap(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }
}
