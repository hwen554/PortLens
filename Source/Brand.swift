import SwiftUI
import AppKit

// 标题、菜单栏和导出的应用图标共用同一个原生符号。
@MainActor enum PortBrand {
    static let displayName = "BoxCat"
    static let symbolName = "app.connected.to.app.below.fill"
    static let menuPointSize: CGFloat = 17

    static func menuImage() -> NSImage? {
        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "\(displayName) 监听端口")?
            .withSymbolConfiguration(.init(pointSize: menuPointSize, weight: .medium)) else {
            NSLog("\(displayName)：系统无法加载菜单栏连接图标。")
            return nil
        }
        image.isTemplate = true
        return image
    }
}

struct PortBrandIcon: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.46, blue: 0.92), Color(red: 0.08, green: 0.25, blue: 0.69)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: PortBrand.symbolName)
                .font(.system(size: size * 0.55, weight: .semibold))
                .foregroundStyle(.white)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
