import SwiftUI
import AppKit

// 单独编译：swiftc Source/Brand.swift Scripts/generate-icons.swift -o /tmp/portlens-icons
// 只负责导出原生视图；ICNS 使用系统 iconutil 打包。
@main struct IconExporter {
    @MainActor static func main() throws {
        guard let output = CommandLine.arguments.dropFirst().first else {
            throw NSError(domain: "PortLens.IconExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "请指定图标导出目录。"])
        }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        let iconset = directory.appendingPathComponent("PortLens.iconset", isDirectory: true)
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

        func write<V: View>(_ view: V, scale: CGFloat, to url: URL) throws {
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw NSError(domain: "PortLens.IconExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法渲染图标：\(url.lastPathComponent)"])
            }
            try png.write(to: url, options: .atomic)
        }
        for size in [16, 32, 128, 256, 512] {
            let artwork = PortBrandIcon(size: CGFloat(size) * 0.875).frame(width: CGFloat(size), height: CGFloat(size))
            try write(artwork, scale: 1, to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
            try write(artwork, scale: 2, to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
        }
        try write(PortBrandIcon(size: 896).frame(width: 1024, height: 1024), scale: 1,
                  to: directory.appendingPathComponent("PortLensIcon.png"))
        // 以实际显示尺寸核对 1×/2×，避免只在大图上判断清晰度。
        for scale in [1, 2] {
            try write(PortBrandIcon(size: 46), scale: CGFloat(scale), to: directory.appendingPathComponent("header-\(scale)x.png"))
            guard let menu = PortBrand.menuImage() else { throw NSError(domain: "PortLens.IconExport", code: 3, userInfo: [NSLocalizedDescriptionKey: "菜单栏图标不可用。没有导出替代图片。"] ) }
            for dark in [false, true] {
                let preview = Image(nsImage: menu).renderingMode(.template).foregroundStyle(dark ? Color.white : Color.black)
                    .frame(width: 28, height: 24).background(dark ? Color(white: 0.18) : Color.white)
                try write(preview, scale: CGFloat(scale), to: directory.appendingPathComponent("menu-\(dark ? "dark" : "light")-\(scale)x.png"))
            }
        }
        print("已导出 10 个 ICNS 尺寸与 1×/2× 原生图标预览。")
    }
}
