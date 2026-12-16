import SwiftUI

/// 两个工具窗口共享导航、留白和表面颜色；跟随系统外观，不影响黑色刘海。
enum WindowLayout {
    static let sidebarWidth: CGFloat = 178
    static func surface(_ light: CGFloat, _ dark: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(white: isDark ? dark : light, alpha: 1)
        })
    }
    static let canvas = surface(0.966, 0.074)
    static let rail = surface(0.92, 0.147)
    static let card = surface(1, 0.15)
    static let selected = surface(0.84, 0.25)

    @MainActor static func configure(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
    }
}

struct WindowShell<Navigation: View, Content: View>: View {
    let title: String
    @ViewBuilder let navigation: () -> Navigation
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 19, weight: .semibold)).padding(.horizontal, 12).padding(.bottom, 13)
                navigation()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.top, 44).padding(.bottom, 16)
            .frame(width: WindowLayout.sidebarWidth, alignment: .leading)
            .background(WindowLayout.rail)
            Divider()
            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.background(WindowLayout.canvas).ignoresSafeArea()
    }
}

struct WindowNavItem: View {
    let icon: String
    let label: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: icon).frame(width: 19).font(.system(size: 15))
                Text(label).font(.system(size: 14, weight: selected ? .medium : .regular))
                    .lineLimit(1).minimumScaleFactor(0.82)
                Spacer(minLength: 0)
            }.padding(.horizontal, 11).frame(height: 36)
                .background(selected ? WindowLayout.selected : Color.primary.opacity(hovered ? 0.055 : 0),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct PreferenceCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 14, weight: .semibold)).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 14) { content() }
                .frame(maxWidth: .infinity, alignment: .leading).padding(17)
                .background(WindowLayout.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

struct PreferenceRow<Control: View>: View {
    let label: String
    @ViewBuilder let control: () -> Control
    init(_ label: String, @ViewBuilder control: @escaping () -> Control) {
        self.label = label
        self.control = control
    }
    var body: some View {
        HStack(spacing: 12) {
            Text(label)
            Spacer(minLength: 0)
            control()
        }.frame(minHeight: 23)
    }
}
