import ImageIO
import SwiftUI

/// 主题。颜色和桌面版 `src/themes.ts` 是同一份；那边的编辑器也会跟着换
struct Theme: Identifiable {
    struct Tones {
        var accent: UInt32
        /// 列表里选中的那张卡片；不写就是主题色
        var selected: UInt32?
        var editor: UInt32
        var list: UInt32
    }
    let id: String
    let name: LocalizedStringKey
    let light: Tones
    let dark: Tones

    static let all: [Theme] = [
        plain("coral", "珊瑚", 0xe5484d, 0xf2555a),
        plain("ocean", "墨蓝", 0x2563eb, 0x60a5fa),
        plain("forest", "森林", 0x15803d, 0x4ade80),
        plain("wisteria", "紫藤", 0x7c3aed, 0xa78bfa),
        plain("amber", "琥珀", 0xc2410c, 0xfb923c),
        Theme(id: "paper", name: "纸张", light: .init(accent: 0xa0522d, editor: 0xfbf7ef, list: 0xf6f0e4), dark: .init(accent: 0xd9a066, selected: 0x9a6a38, editor: 0x211d18, list: 0x1e1a15)),
        Theme(id: "graphite", name: "石墨", light: .init(accent: 0x3f3f46, selected: 0x52525b, editor: 0xffffff, list: 0xffffff), dark: .init(accent: 0xd4d4d8, selected: 0x52525b, editor: 0x18181b, list: 0x18181b)),
    ]
    /// 深色下的主题色比较亮，白字压上去看不清：选中的卡片用浅色那一档
    private static func plain(_ id: String, _ name: LocalizedStringKey, _ light: UInt32, _ dark: UInt32) -> Theme {
        Theme(id: id, name: name, light: .init(accent: light, editor: 0xffffff, list: 0xffffff), dark: .init(accent: dark, selected: light, editor: 0x1e1e20, list: 0x1e1e20))
    }

    static func named(_ id: String) -> Theme { all.first { $0.id == id } ?? all[0] }

    var accent: Color { Self.color(light.accent, dark.accent) }
    var selected: Color { Self.color(light.selected ?? light.accent, dark.selected ?? dark.accent) }
    var editor: Color { Self.color(light.editor, dark.editor) }
    var list: Color { Self.color(light.list, dark.list) }

    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(rgb: dark) : NSColor(rgb: light) })
        #else
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: dark) : UIColor(rgb: light) })
        #endif
    }
}

#if os(macOS)
private typealias PlatformColor = NSColor
#else
private typealias PlatformColor = UIColor
#endif
private extension PlatformColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

#if os(macOS)
/// 透出窗口后面桌面的毛玻璃
struct Backdrop: NSViewRepresentable {
    var dark = false
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.appearance = dark ? NSAppearance(named: .darkAqua) : nil }
}
#endif

#if os(macOS)
/// 放在列表的一行里：关掉系统自己画的选中底色，选中的样子由卡片来画。键盘上下选择照常能用
struct PlainSelection: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var v: NSView? = self
            while let now = v {
                if let t = now as? NSTableView { t.selectionHighlightStyle = .none; return }
                v = now.superview
            }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ v: Probe, context: Context) {}
}
#endif

/// 列表那一栏的底：Mac 上是半透明的，别处是主题的底色
struct ListBackground: ViewModifier {
    @Environment(AppSettings.self) private var settings
    func body(content: Content) -> some View {
        content.scrollContentBackground(.hidden).background {
            #if os(macOS)
            ZStack { Backdrop(); settings.palette.list.opacity(0.72) }.ignoresSafeArea()
            #else
            settings.palette.list.ignoresSafeArea()
            #endif
        }
    }
}

/// 笔记旁边 `assets/` 里图片的小图
struct NoteThumb: View {
    let url: URL
    @State private var image: CGImage?
    private final class Box { let image: CGImage; init(_ i: CGImage) { image = i } }
    nonisolated(unsafe) private static let cache = NSCache<NSURL, Box>()

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 2).resizable().scaledToFill() } else { Rectangle().fill(.quaternary) }
        }
        .frame(width: 92, height: 60)
        .clipShape(.rect(cornerRadius: 7))
        .task(id: url) {
            if let hit = Self.cache.object(forKey: url as NSURL) { image = hit.image; return }
            let url = url
            let made = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 240] as CFDictionary)
            }.value
            if let made { Self.cache.setObject(Box(made), forKey: url as NSURL); image = made }
        }
    }
}
