import Cocoa

/// 统一的深浅配色。
///
/// 面板里的颜色必须是**动态颜色**：`NSColor.labelColor` / `controlBackgroundColor` 会随系统外观解析，
/// 但 `CALayer.backgroundColor` 一旦写入 CGColor 就定死了，系统切到夜间模式时不会自己变。
/// 之前正是这个原因：卡片底色停在浅色，文字却变成深色模式的白字，于是白底白字看不见。
///
/// 约定：
/// - 颜色只在这里定义，面板/设置不再散落写死的 RGB；
/// - 所有把颜色写进 layer 的视图都继承 `ThemedLayerView`，外观变化时重写一次；
/// - 自绘视图（渐变背景、曲线）在 `draw` 里直接取动态颜色，按当前 effectiveAppearance 解析。
enum Theme {

    /// 深浅两套值做成的动态颜色（随 effectiveAppearance 解析）
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    /// 某个外观下是不是深色
    static func isDark(_ appearance: NSAppearance = NSApp.effectiveAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    // MARK: - 面板

    /// 面板纯色底（浅色：淡蓝白渐变；深色：近黑灰渐变）
    static let panelGradientStart = dynamic(
        light: NSColor(calibratedRed: 0.89, green: 0.95, blue: 0.99, alpha: 1),
        dark: NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.13, alpha: 1))
    static let panelGradientEnd = dynamic(
        light: NSColor.white,
        dark: NSColor(calibratedRed: 0.15, green: 0.16, blue: 0.18, alpha: 1))

    /// 卡片底色：浅色近白，深色深灰
    static let cardBackground = dynamic(
        light: NSColor(calibratedWhite: 0.99, alpha: 1),
        dark: NSColor(calibratedWhite: 0.135, alpha: 1))
    /// 卡片描边
    static let cardBorder = dynamic(
        light: NSColor(calibratedWhite: 0.45, alpha: 0.18),
        dark: NSColor(calibratedWhite: 0.85, alpha: 0.16))

    /// 占比条的轨道 / 填充
    static let track = dynamic(
        light: NSColor(calibratedWhite: 0.5, alpha: 0.18),
        dark: NSColor(calibratedWhite: 0.9, alpha: 0.16))
    /// 填充用固定灰度，不用 labelColor：labelColor 在 dynamic 闭包里会按「创建时」外观解析，夜间会留成黑色
    static let barFill = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(calibratedWhite: 0.96, alpha: 0.88)
        }
        return NSColor(calibratedWhite: 0.08, alpha: 0.78)
    }

    /// 操作提示条
    static let toastBackground = dynamic(
        light: NSColor.black.withAlphaComponent(0.78),
        dark: NSColor(calibratedWhite: 0.22, alpha: 0.96))
}

/// 把颜色写进 CALayer 的视图：外观一变就重写，避免 layer 颜色停在旧模式。
class ThemedLayerView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        needsDisplay = true
    }

    /// 重写 layer 颜色（子类覆盖；也要在 init 末尾主动调一次）
    func applyTheme() {}

    /// 把动态颜色按本视图当前外观解析成 CGColor
    /// （回调里 NSAppearance.current 未必已经切好，用 performAsCurrentDrawingAppearance 兜底）
    func cgColor(_ color: NSColor) -> CGColor {
        var resolved = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = color.cgColor
        }
        return resolved
    }
}

/// 面板纯色背景：按当前外观画浅/深两套渐变
final class ThemedBackgroundView: ThemedLayerView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        path.addClip()
        NSGradient(starting: Theme.panelGradientStart,
                   ending: Theme.panelGradientEnd)?.draw(in: bounds, angle: -90)
    }
}

/// 只负责一块纯色 + 圆角的视图（进度条轨道/填充、提示条）
final class ThemeColorView: ThemedLayerView {
    var color: NSColor = .clear
    var cornerRadius: CGFloat = 0

    convenience init(color: NSColor, cornerRadius: CGFloat = 0) {
        self.init(frame: .zero)
        self.color = color
        self.cornerRadius = cornerRadius
        applyTheme()
    }

    override func applyTheme() {
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.backgroundColor = cgColor(color)
    }
}
