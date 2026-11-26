import AppKit
import SwiftUI

/// 专属 NSPanel，确保不抢夺焦点且支持穿透与全屏置顶。
public final class SubtitlePanel: NSPanel {
    public override var canBecomeKey: Bool {
        false
    }

    public override var canBecomeMain: Bool {
        false
    }
}

/// 悬浮字幕窗口控制器。
///
/// 契约与特性：
/// 1. `NSPanel`: 非激活、不抢焦点（canBecomeKey = false, .nonactivatingPanel）；
/// 2. 置顶: `level = .floating`；
/// 3. 跨所有 Space 并可出现在全屏 App 之上: `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`；
/// 4. 可拖动、可调整大小: `isMovableByWindowBackground = true`, styleMask 含 `.resizable`；
/// 5. 透明度可调: `alphaValue` 同步自 `viewModel.opacity`；
/// 6. 点击穿透: `ignoresMouseEvents` 同步自 `viewModel.isClickThrough`；
/// 7. 窗口位置、大小持久化: 使用 UserDefaults 恢复与记录。
@MainActor
public final class SubtitleWindowController: NSWindowController, SubtitleWindowManaging {
    public static let shared = SubtitleWindowController()

    public let viewModel: SubtitleViewModel
    private let panel: SubtitlePanel

    public convenience init() {
        self.init(viewModel: SubtitleViewModel())
    }

    public init(viewModel: SubtitleViewModel) {
        self.viewModel = viewModel

        let panel = SubtitlePanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 180),
            styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.title = NSLocalizedString("Scribe 字幕", comment: "")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 320, height: 100)
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true

        self.panel = panel
        super.init(window: panel)

        let subtitleView = SubtitleView(viewModel: viewModel)
        let hostingController = NSHostingController(rootView: subtitleView)
        panel.contentViewController = hostingController

        // 恢复窗口位置与大小
        restoreWindowFrame()

        // 应用初始透明度与点击穿透
        setOpacity(viewModel.opacity)
        setClickThrough(viewModel.isClickThrough)

        // 绑定 ViewModel 状态变化
        viewModel.onClickThroughChanged = { [weak self] clickThrough in
            self?.setClickThrough(clickThrough)
        }
        viewModel.onOpacityChanged = { [weak self] opacity in
            self?.setOpacity(opacity)
        }
        viewModel.onVisibilityChanged = { [weak self] visible in
            if visible {
                self?.showSubtitleWindow()
            } else {
                self?.hideSubtitleWindow()
            }
        }

        // 保存窗口位置变化
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidMoveOrResize),
            name: NSWindow.didMoveNotification,
            object: panel
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidMoveOrResize),
            name: NSWindow.didResizeNotification,
            object: panel
        )

        if viewModel.isVisible {
            showSubtitleWindow()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public var isWindowVisible: Bool {
        panel.isVisible
    }

    public func showSubtitleWindow() {
        panel.orderFrontRegardless()
    }

    public func hideSubtitleWindow() {
        panel.orderOut(nil)
    }

    public func toggleSubtitleWindow() {
        if isWindowVisible {
            hideSubtitleWindow()
            viewModel.isVisible = false
        } else {
            showSubtitleWindow()
            viewModel.isVisible = true
        }
    }

    public func setClickThrough(_ clickThrough: Bool) {
        panel.ignoresMouseEvents = clickThrough
    }

    public func setOpacity(_ opacity: Double) {
        panel.alphaValue = CGFloat(min(max(opacity, 0.2), 1.0))
    }

    // MARK: - 窗口位置持久化

    private func restoreWindowFrame() {
        if let savedString = RuntimeEnvironment.appUserDefaults.string(forKey: "ScribeSubtitleWindowFrame") {
            panel.setFrame(from: savedString)
        } else {
            // 默认居中偏底部（距离屏幕底边缘 80pt）
            if let screen = NSScreen.main {
                let screenFrame = screen.visibleFrame
                let defaultWidth: CGFloat = 560
                let defaultHeight: CGFloat = 180
                let x = screenFrame.origin.x + (screenFrame.width - defaultWidth) / 2
                let y = screenFrame.origin.y + 80
                panel.setFrame(NSRect(x: x, y: y, width: defaultWidth, height: defaultHeight), display: true)
            }
        }
    }

    @objc private func windowDidMoveOrResize() {
        RuntimeEnvironment.appUserDefaults.set(panel.frameDescriptor, forKey: "ScribeSubtitleWindowFrame")
    }
}
