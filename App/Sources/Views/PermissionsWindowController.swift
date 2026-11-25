import AppKit
import ScribeCapture
import SwiftUI

/// 权限引导独立窗口控制器。
///
/// 遵循 macOS 菜单栏应用标准窗口管理：
/// - 采用独立普通 NSWindow（非菜单栏悬浮面板）；
/// - 居中显示、包含标准标题栏与关闭按钮；
/// - 窗口关闭时不释放对象（isReleasedWhenClosed = false），保证多次弹出安全高效；
/// - 提供单例与依赖注入支持。
@MainActor
public final class PermissionsWindowController: NSWindowController, PermissionsWindowManaging {
    public static let shared = PermissionsWindowController()

    public let viewModel: PermissionsGuideViewModel

    public convenience init() {
        self.init(viewModel: PermissionsGuideViewModel())
    }

    public init(viewModel: PermissionsGuideViewModel) {
        self.viewModel = viewModel

        let guideView = PermissionsGuideView(viewModel: viewModel)
        let hostingController = NSHostingController(rootView: guideView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 460),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = NSLocalizedString("Scribe 权限引导", comment: "")
        window.contentViewController = hostingController
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = false

        super.init(window: window)

        viewModel.onClose = { [weak self] in
            self?.closePermissionsWindow()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var isWindowVisible: Bool {
        window?.isVisible ?? false
    }

    public func showPermissionsWindow() {
        guard let window = self.window else { return }
        viewModel.refresh()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func closePermissionsWindow() {
        window?.close()
    }
}
