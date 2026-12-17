import SwiftUI

/// Local Lobe Icons artwork (MIT, Resources/AIIcons/LICENSE).
/// https://github.com/lobehub/lobe-icons/tree/master/packages/static-svg/icons
struct AIToolIcon: View {
    let tool: AITool
    var size: CGFloat = 18

    private static let icons: [AITool: NSImage] = {
        var images = [AITool: NSImage]()
        let directory = Bundle.main.resourceURL?.appending(path: "AIIcons")
        for tool in AITool.allCases {
            let name = tool == .codex ? "codex.svg" : "deepseek.svg"
            if let url = directory?.appending(path: name), let image = NSImage(contentsOf: url) {
                images[tool] = image
            } else if Bundle.main.bundleURL.pathExtension != "app" {
                // A direct `swift build` has no .app resource folder.
                let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
                images[tool] = NSImage(contentsOf: root.appending(path: "Resources/AIIcons/" + name))
            }
        }
        return images
    }()

    var body: some View {
        Group {
            if let icon = Self.icons[tool] {
                Image(nsImage: icon).renderingMode(.original).resizable().scaledToFit()
            } else { Image(systemName: tool.symbol) }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
