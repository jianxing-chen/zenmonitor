//
//  AppDelegate.swift
//  zenmux-monitor
//
//  macOS 菜单栏状态项管理器
//  使用原生 NSStatusItem + 自定义 NSView 绘制双进度条
//  替代 MenuBarExtra（其 label 宽度受系统硬限制）
//

import AppKit
import SwiftUI

// MARK: - 用量配色（下拉面板统一蓝→橙→红三档）

/// 下拉面板中所有按「占比」变色的控件统一使用此配色，
/// 避免色值在 QuotaRow 等多处重复定义、改一处忘一处。
enum UsagePalette {
    /// 低占比（< 50%）：蓝
    static let low    = Color(red: 0.18, green: 0.56, blue: 0.98)
    /// 中占比（50% ~ 80%）：橙
    static let mid    = Color(red: 0.98, green: 0.67, blue: 0.19)
    /// 高占比（> 80%）：红
    static let high   = Color(red: 0.90, green: 0.34, blue: 0.31)

    /// 按占比返回对应档位颜色。
    static func color(for fraction: Double) -> Color {
        if fraction > 0.8 { return high }
        if fraction > 0.5 { return mid }
        return low
    }
}

// MARK: - 下拉面板语义色（与设置界面对齐）

enum MenuPalette {
    static let surface = Color(nsColor: .windowBackgroundColor)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let border = Color(nsColor: .separatorColor)
    static let primary = Color(nsColor: .labelColor)
    static let secondary = Color(nsColor: .secondaryLabelColor)
    static let tertiary = Color(nsColor: .tertiaryLabelColor)
}

/// 每个源只保留一张不透明卡片，内部不再叠加半透明小卡。
private struct MenuCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(10)
            .background(
                MenuPalette.card,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(MenuPalette.border, lineWidth: 1)
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }
}

private extension View {
    func menuCard() -> some View { modifier(MenuCardModifier()) }
    func menuSurface() -> some View { background(MenuPalette.surface) }
}

/// NSMenu 的原生背景与 item 边界会透过非不透明的 SwiftUI 宿主层，
/// 在顶部/底部和部分行边界画出灰色带。铺一层与窗口同色的不透明底色，
/// 保留系统滚动箭头与阴影，同时彻底遮住这些原生绘制残线。
private final class MenuOpaqueBackdropView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = true
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackdropColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackdropColor()
    }

    private func updateBackdropColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(rect: dirtyRect).fill()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let menuContentWidth: CGFloat = 336
    /// 每个源独立的状态栏项（按 sourceID 索引），随设置开关动态创建/销毁
    private var statusItems: [String: NSStatusItem] = [:]
    /// 与 statusItems 一一对应的离屏渲染视图
    private var statusBarViews: [String: StatusItemRenderable] = [:]
    /// 下拉面板菜单（单实例，挂到第一个可见状态栏项上）
    private let dropdownMenu = NSMenu()
    private var settingsWindow: NSWindow?
    private var appearanceObservers: [NSObjectProtocol] = []
    private var localNotificationObservers: [NSObjectProtocol] = []
    private var isShuttingDown = false
    private let registry = SourceRegistry.shared
    private var sizeObservers: [MenuHostingSizeObserver] = []
    /// 当前菜单会话展示的源 ID；打开期间仅在结构不变时原地更新内容，
    /// 避免 removeAllItems() 使 NSMenuItemViewer 失效并出现空白/残线。
    private var displayedSourceIDs: [String] = []
    /// 下拉面板是否处于打开状态（menuWillOpen/menuDidClose 维护），
    /// 供「打开期间数据到达后更新面板内容」判断使用
    private var isDropdownMenuOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItems()
        observeAPIService()
        observeAppearanceChanges()
        // 启动所有源：Zenmux 走 handleAppLaunch，DeepSeek/Kimi 的缓存恢复已在各自 init 中
        registry.sources.forEach { source in
            if let zenmux = source as? ZenmuxAPIService {
                zenmux.handleAppLaunch()
            }
        }
        // 启动全局自动刷新定时器：各源统一跟随设置面板「自动刷新间隔」
        registry.startAutoRefresh()
        // 自动刷新 tick 完成后，面板若仍打开则同步更新内容（消除打开期间数据不更新的盲区）
        registry.onAutoRefreshTick = { [weak self] in
            self?.rebuildMenuIfOpen()
        }
        // 预热 Logo 单色化静态缓存：static let 首次初始化会同步执行逐像素处理，
        // 启动时提前完成（字节缓冲实现开销极低），避免首次状态栏渲染时的尖峰
        Task { @MainActor in
            _ = StatusBarView.kimiBadgeLogo
            _ = StatusBarView.zhipuBadgeLogo
            _ = StatusBarView.arkBadgeLogo
            _ = StatusBarView.tavilyBadgeLogo
            _ = StatusBarView.openCodeBadgeLogo
            _ = StatusBarView.stepFunBadgeLogo
            _ = StatusBarView.qianwenBadgeLogo
            _ = PanelLogo.zenmux
        }
    }

    func applicationWillTerminate(_ notification: Notification) {

        let distributedCenter = DistributedNotificationCenter.default()
        appearanceObservers.forEach { distributedCenter.removeObserver($0) }
        appearanceObservers.removeAll()

        let localCenter = NotificationCenter.default
        localNotificationObservers.forEach { localCenter.removeObserver($0) }
        localNotificationObservers.removeAll()

        performShutdownCleanup()
    }

    // MARK: - 数据观察（任一源状态变化时同步状态栏）

    @MainActor
    private func observeAPIService() {
        registry.sources.forEach { source in
            let sourceID = source.sourceID
            source.onStateChange = { [weak self] in
                self?.handleSourceStateChange(sourceID)
            }
        }
        syncStatusItems()
    }

    /// 单源状态变化的增量处理（B3 优化）：内容变化时只重渲染该源的状态栏项，
    /// 避免每次通知都把全部可见项全量重位图渲染一遍；
    /// 结构变化（数据出现/消失导致项需创建/删除）时回退全量同步。
    /// 面板内容的实时同步由全局定时器 tick 的 rebuildMenuIfOpen 承担，与状态栏解耦。
    private func handleSourceStateChange(_ sourceID: String) {
        guard !isShuttingDown else { return }
        guard let source = registry.source(withID: sourceID) else {
            syncStatusItems()
            return
        }
        let settings = SettingsManager.shared
        let shouldBeVisible = settings.statusBarEnabled(for: sourceID) && statusContentAvailable(for: source)
        let exists = statusItems[sourceID] != nil
        guard shouldBeVisible == exists else {
            syncStatusItems()
            return
        }
        guard shouldBeVisible,
              let view = statusBarViews[sourceID],
              let item = statusItems[sourceID],
              let button = item.button else { return }
        // 防御性重绑（与 syncStatusItems 同策略，杜绝弱引用失效导致的串扰）
        rebindStatusBarView(view, to: source)
        renderStatusBarView(view, into: item, button: button)
    }

    // MARK: - 状态栏项（每源一项，按设置开关动态管理）

    private func setupStatusItems() {
        dropdownMenu.delegate = self

        // 设置面板的状态栏开关变更时重建
        let settingsObserver = NotificationCenter.default.addObserver(
            forName: .statusBarSettingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncStatusItems()
            }
        }
        localNotificationObservers.append(settingsObserver)

        syncStatusItems()
    }

    private func observeAppearanceChanges() {
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateAllStatusItems()
            }
        }
        appearanceObservers = [observer]

        // 状态栏自身背景变深/变浅时也需重绘（与系统外观切换独立）
        let statusBarObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleStatusItemChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateAllStatusItems()
            }
        }
        appearanceObservers.append(statusBarObserver)
    }

    /// 按设置开关与数据可用性同步所有状态栏项：创建/移除/重绘，
    /// 并把下拉菜单挂到第一个可见项上
    @MainActor
    private func syncStatusItems() {
        guard !isShuttingDown else { return }
        let settings = SettingsManager.shared
        var visibleIDs: [String] = []

        for source in registry.sources {
            let id = source.sourceID
            if settings.statusBarEnabled(for: id), statusContentAvailable(for: source) {
                visibleIDs.append(id)
                if statusItems[id] == nil {
                    createStatusItem(for: source)
                }
                // 防御性重绑：每次同步都确保视图绑定到本 ID 对应的源，
                // 杜绝弱引用失效/绑定错误导致的跨源内容串扰
                rebindStatusBarView(statusBarViews[id], to: source)
                if let view = statusBarViews[id], let item = statusItems[id], let button = item.button {
                    renderStatusBarView(view, into: item, button: button)
                }
            } else {
                removeStatusItem(id: id)
            }
        }

        // 下拉菜单挂到所有可见项：点击任一源的状态栏图标都能弹出面板；
        // NSMenu 单实例共享，menuWillOpen 时统一重建内容
        for (id, item) in statusItems {
            item.menu = visibleIDs.contains(id) ? dropdownMenu : nil
        }

        // 兜底：所有源开关全部关闭时，保留一个仅显示 App Logo 的状态栏项，
        // 确保用户始终能点击打开下拉面板进入设置重新开启显示；
        // 任一源可见时移除兜底项，避免重复占位
        if visibleIDs.isEmpty {
            showFallbackLogoItem()
        } else {
            removeStatusItem(id: Self.fallbackSourceID)
        }
    }

    /// 兜底 Logo 状态栏项的保留 ID（不属于任何监控源）
    private static let fallbackSourceID = "__fallback_logo__"

    /// 创建（或刷新）兜底 Logo 状态栏项并挂载下拉菜单
    @MainActor
    private func showFallbackLogoItem() {
        if statusItems[Self.fallbackSourceID] == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = item.button {
                button.title = ""
                button.imagePosition = .imageOnly
                button.imageScaling = .scaleNone
            }
            let view = StatusBarView(frame: NSRect(x: 0, y: 0, width: 49, height: 22))
            view.registry = registry
            view.forceLogo = true
            statusBarViews[Self.fallbackSourceID] = view
            statusItems[Self.fallbackSourceID] = item
        }
        if let view = statusBarViews[Self.fallbackSourceID],
           let item = statusItems[Self.fallbackSourceID],
           let button = item.button {
            renderStatusBarView(view, into: item, button: button)
            item.menu = dropdownMenu
        }
    }

    /// 仅重绘已存在的状态栏项（明暗外观变化时用，不增删项）
    @MainActor
    private func updateAllStatusItems() {
        guard !isShuttingDown else { return }
        for (id, item) in statusItems {
            guard let view = statusBarViews[id], let button = item.button else { continue }
            renderStatusBarView(view, into: item, button: button)
        }
    }

    /// 源是否有可展示的状态栏内容：Zenmux 已配置 Key 但暂无数据时有 Logo 回退；
    /// 未配置 Key 的源不占用状态栏（与下拉面板静默隐藏规则一致）；
    /// 配额型需双窗口，余额型需有快照
    private func statusContentAvailable(for source: any MonitoredSource) -> Bool {
        if source.sourceID == "zenmux" {
            return SettingsManager.shared.apiKey?.isEmpty == false
        }
        guard let snapshot = source.snapshot else { return false }
        switch snapshot {
        case .quota(let quota): return quota.windows.count >= 1
        case .balance: return true
        }
    }

    private func createStatusItem(for source: any MonitoredSource) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.title = ""
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
        }
        statusBarViews[source.sourceID] = makeStatusBarView(for: source)
        statusItems[source.sourceID] = item
    }

    private func removeStatusItem(id: String) {
        guard let item = statusItems[id] else { return }
        item.menu = nil
        NSStatusBar.system.removeStatusItem(item)
        statusItems[id] = nil
        statusBarViews[id] = nil
    }

    /// 防御性重绑：把渲染视图重新绑定到当前源。
    /// StatusBarView.targetSource / DeepSeekBalanceStatusView.source 均为弱引用，
    /// 一旦失效会回退渲染其他源（primaryQuotaSource）的数据，
    /// 造成状态栏项内容串扰；因此每次同步都强制重写绑定
    private func rebindStatusBarView(_ view: StatusItemRenderable?, to source: any MonitoredSource) {
        if let sbv = view as? StatusBarView {
            sbv.registry = registry
            sbv.targetSource = source
        } else if let dsv = view as? DeepSeekBalanceStatusView {
            dsv.source = source as? DeepSeekAPIService
        }
    }

    /// 按源类型创建离屏渲染视图：配额型（Zenmux/Kimi）双进度条，余额型（DeepSeek）紧凑文本。
    /// 每个源（含 Zenmux）都创建独立视图实例：历史上的共享实例在
    /// 多源场景下存在状态残留/串扰风险，统一为每源一新实例
    private func makeStatusBarView(for source: any MonitoredSource) -> StatusItemRenderable {
        switch source.sourceID {
        case "deepseek":
            let view = DeepSeekBalanceStatusView(frame: NSRect(x: 0, y: 0, width: 60, height: 22))
            view.source = source as? DeepSeekAPIService
            return view
        default:
            // Zenmux / Kimi / 火山方舟及未来配额型源：双进度条视图；
            // 仅 Zenmux 无数据时回退 App Logo（主源始终可见的产品入口）；
            // Kimi / 火山方舟加品牌徽章且不画百分比（与 Zenmux 带百分比的样式区分）
            let view = StatusBarView(frame: NSRect(x: 0, y: 0, width: 49, height: 22))
            view.registry = registry
            view.targetSource = source
            view.showsLogoFallback = source.sourceID == "zenmux"
            if source.sourceID == "kimi" {
                view.badgeImage = StatusBarView.kimiBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            } else if source.sourceID == "zhipu" {
                view.badgeImage = StatusBarView.zhipuBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            } else if source.sourceID == "ark" {
                view.badgeImage = StatusBarView.arkBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            } else if source.sourceID == "tavily" {
                view.badgeImage = StatusBarView.tavilyBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            } else if source.sourceID == "opencode" {
                view.badgeImage = StatusBarView.openCodeBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            } else if source.sourceID == "stepfun" {
                view.badgeImage = StatusBarView.stepFunBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            } else if source.sourceID == "qianwen" {
                view.badgeImage = StatusBarView.qianwenBadgeLogo
                view.showsSourceBadge = true
                view.showsPercentText = false
            }
            return view
        }
    }

    /// 渲染视图位图并应用到状态栏按钮；宽度随内容自适应
    private func renderStatusBarView(_ view: StatusItemRenderable, into item: NSStatusItem, button: NSStatusBarButton) {
        view.appearance = button.effectiveAppearance
        let image = view.renderedImage()
        button.image = image
        item.length = image.size.width
        button.needsDisplay = true
    }

    // MARK: - 菜单构建（懒加载）

    /// 当前应展示的源：有数据的源 + 已配置但拉取失败的源；
    /// 全部无数据时展示全部占位，顺序跟随用户设置。
    private func menuDisplaySources() -> [any MonitoredSource] {
        let ordered = registry.orderedSources
        let withData = ordered.filter { $0.snapshot != nil }
        // errored 条件已含 snapshot == nil，与 withData 天然互斥，直接拼接
        let errored = ordered.filter { $0.snapshot == nil && $0.lastError != nil }
        let visible = withData + errored
        return visible.isEmpty ? ordered : visible
    }

    private func makeHeaderView() -> MenuGlobalHeaderView {
        MenuGlobalHeaderView(
            registry: registry,
            onSettings: { [weak self] in self?.openSettings() },
            onRefresh: { [weak self] in self?.refreshData() },
            onQuit: { [weak self] in self?.quitApp() },
            isRefreshing: registry.isAnyRefreshing,
            isShuttingDown: isShuttingDown
        )
    }

    private func makeSourceView(for source: any MonitoredSource) -> AnyView {
        if let snapshot = source.snapshot {
            switch snapshot {
            case .quota(let quotaSnapshot):
                var section = SourceQuotaSection(source: source, snapshot: quotaSnapshot)
                // 详情展开/收起改变 SwiftUI 高度后 KVO 未必触发，
                // 用回调延时强制重测菜单项高度，确保展开内容完整可见
                section.onToggleDetails = { [weak self] in
                    self?.scheduleMenuLayoutSync()
                }
                return AnyView(section)
            case .balance(let balanceSnapshot):
                return AnyView(SourceBalanceSection(source: source, snapshot: balanceSnapshot))
            }
        }

        // 兜底：无数据时显示占位（仅当所有源都无数据时才会走到这里）
        return AnyView(SourcePlaceholderSection(source: source))
    }

    private func buildMenuItems(into menu: NSMenu) {
        sizeObservers.forEach { $0.stop() }
        sizeObservers.removeAll()
        displayedSourceIDs.removeAll()

        // 全局 Header：App 名 + 更新时间 + 右上角操作组。
        let headerItem = NSMenuItem()
        let headerView = makeHeaderView()
        let hosting = NSHostingView(rootView: AnyView(headerView.frame(width: menuContentWidth)))
        hosting.autoresizingMask = [.width]
        let headerSize = hosting.fittingSize
        hosting.frame = NSRect(x: 0, y: 0, width: menuContentWidth, height: headerSize.height)
        headerItem.view = hosting
        menu.addItem(headerItem)

        // 动态构建每个启用的源区块（源之间不加分隔线：
        // 各区块已有圆角卡片背景与描边，仅靠卡片自身分组，减少视觉噪音）
        let displaySources = menuDisplaySources()
        displayedSourceIDs = displaySources.map(\.sourceID)

        for source in displaySources {
            let item = NSMenuItem()
            let view = makeSourceView(for: source)
            let hosting = NSHostingView(rootView: AnyView(view.frame(width: menuContentWidth)))
            hosting.autoresizingMask = [.width]
            let size = hosting.fittingSize
            hosting.frame = NSRect(x: 0, y: 0, width: menuContentWidth, height: size.height)
            item.view = hosting
            menu.addItem(item)

            // KVO 监听内容尺寸变化：数据异步返回后 fittingSize 变化，
            // 需更新 frame 避免内容被裁剪（覆盖安装后首次无缓存时尤为明显）
            let observer = MenuHostingSizeObserver(
                hostingView: hosting, menu: menu, menuContentWidth: menuContentWidth
            )
            sizeObservers.append(observer)
            observer.start()
        }
    }

    /// 在 NSMenu 原生滚动视图下方铺一层不透明底色，遮住透出的灰色边界与滚动区色带。
    private func installOpaqueMenuBackdrop() {
        guard let window = NSApp.windows.first(where: {
            $0.isVisible && $0.level == .popUpMenu &&
            $0.contentView?.subviews.contains(where: { $0 is NSScrollView }) == true
        }), let content = window.contentView,
              let scrollView = content.subviews.first(where: { $0 is NSScrollView }),
              !content.subviews.contains(where: { $0 is MenuOpaqueBackdropView }) else { return }

        let backdrop = MenuOpaqueBackdropView(frame: content.bounds)
        content.addSubview(backdrop, positioned: .below, relativeTo: scrollView)
    }

    /// 面板仍处于打开状态时，用最新数据更新菜单内容。
    /// NSMenu 打开期间 removeAllItems() 会重建 NSMenuItemViewer，导致其 frame
    /// 变成 0×0 并出现空白或横向残线；因此结构不变时只原地替换 SwiftUI rootView。
    /// 源列表增删或顺序变化时留到下次打开重建，避免破坏正在追踪的菜单项。
    private func rebuildMenuIfOpen() {
        guard isDropdownMenuOpen, !isShuttingDown else { return }

        if let headerHosting = dropdownMenu.items.first?.view as? NSHostingView<AnyView> {
            headerHosting.rootView = AnyView(makeHeaderView().frame(width: menuContentWidth))
            fitMenuHostingView(headerHosting)
        }

        let displaySources = menuDisplaySources()
        let sourceIDs = displaySources.map(\.sourceID)
        guard sourceIDs == displayedSourceIDs,
              dropdownMenu.items.count == sourceIDs.count + 1 else { return }

        for (index, source) in displaySources.enumerated() {
            guard let hosting = dropdownMenu.items[index + 1].view as? NSHostingView<AnyView> else { return }
            let view = makeSourceView(for: source)
            hosting.rootView = AnyView(view.frame(width: menuContentWidth))
            fitMenuHostingView(hosting)
        }
        dropdownMenu.update()
    }

    @MainActor
    private func fitMenuHostingView(_ hosting: NSHostingView<AnyView>) {
        hosting.invalidateIntrinsicContentSize()
        let size = hosting.fittingSize
        guard abs(size.height - hosting.frame.height) > 1 else { return }
        hosting.frame = NSRect(x: 0, y: 0, width: menuContentWidth, height: size.height)
    }

    private func openSettings() {
        guard !isShuttingDown else { return }
        if settingsWindow == nil {
            let hosting = NSHostingView(rootView: SettingsView())
            settingsHostingView = hosting
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: Self.settingsWindowWidth, height: 360),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "Zenmonitor 设置"
            win.contentView = hosting
            win.minSize = NSSize(width: 400, height: 300)
            win.isReleasedWhenClosed = false
            win.delegate = self
            settingsWindow = win
            fitSettingsWindowToContent()
            win.center()
        } else {
            // 内容可能随源数量/控件状态变化，每次打开重新适配高度
            fitSettingsWindowToContent()
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 设置窗口固定宽度（高度随内容自适应）
    private static let settingsWindowWidth: CGFloat = 440

    /// 设置窗口宿主视图缓存：每次打开时按内容重算窗口高度
    private var settingsHostingView: NSHostingView<SettingsView>?

    /// 按内容理想高度自适应设置窗口：夹在 [320, min(720, 屏幕可用高度-60)] 区间，
    /// 内容多时不截断（超出上限由内部 ScrollView 承担滚动），内容少时无大片空白；
    /// 调整时保持窗口顶边不动，向下扩展
    private func fitSettingsWindowToContent() {
        guard let win = settingsWindow, let hosting = settingsHostingView else { return }
        // 先固定到目标宽度再测理想高度，保证 fittingSize 准确
        hosting.frame = NSRect(x: 0, y: 0, width: Self.settingsWindowWidth,
                               height: max(hosting.frame.height, 1))
        let screenLimit = (win.screen ?? NSScreen.main).map { $0.visibleFrame.height - 60 } ?? 760
        let target = min(max(hosting.fittingSize.height, 320), min(720, screenLimit))
        guard abs(win.frame.height - target) > 4 else { return }
        var frame = win.frame
        frame.origin.y -= target - frame.height
        frame.size.height = target
        win.setFrame(frame, display: true)
    }

    private func quitApp() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        NSApplication.shared.terminate(nil)
    }

    private func refreshData() {
        guard !isShuttingDown else { return }
        Task { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            await self.registry.refreshAll()
            self.syncStatusItems()
            // 面板打开期间点刷新：数据到达后原地更新菜单内容，无需关闭重开
            self.rebuildMenuIfOpen()
        }
    }

    // MARK: - NSMenuDelegate（懒加载菜单）

    func menuWillOpen(_ menu: NSMenu) {
        guard !isShuttingDown else { return }
        isDropdownMenuOpen = true
        menu.minimumWidth = menuContentWidth
        if !menu.items.isEmpty { menu.removeAllItems() }
        buildMenuItems(into: menu)
        // 菜单窗口在 menuWillOpen 当下尚未完成挂载，下一 runloop 再铺不透明底色。
        DispatchQueue.main.async { [weak self] in
            self?.installOpaqueMenuBackdrop()
        }
        // 打开时不再主动拉取：自动刷新由 SourceRegistry 全局定时器驱动（跟随「自动刷新间隔」+ 每源倍率），
        // 打开期间的数据到达由 onAutoRefreshTick → rebuildMenuIfOpen 同步；手动刷新走右上角刷新按钮
    }

    func menuDidClose(_ menu: NSMenu) {
        guard !isShuttingDown else { return }
        isDropdownMenuOpen = false
        sizeObservers.forEach { $0.stop() }
        sizeObservers.removeAll()
        displayedSourceIDs.removeAll()
        menu.removeAllItems()
    }

    /// 详情展开/收起后强制同步菜单项高度：分两次延时重测，
    /// 覆盖 SwiftUI 布局提交的时序不确定性
    private func scheduleMenuLayoutSync() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            self?.syncMenuLayout()
            try? await Task.sleep(nanoseconds: 140_000_000)
            self?.syncMenuLayout()
        }
    }

    /// 重测所有菜单项宿主视图高度并刷新菜单排布
    @MainActor
    private func syncMenuLayout() {
        for observer in sizeObservers { observer.syncNow() }
    }

    func windowWillClose(_ notification: Notification) {
        guard !isShuttingDown else { return }
        if let win = notification.object as? NSWindow, win == settingsWindow {
            win.contentView = nil
            settingsWindow = nil
            settingsHostingView = nil
        }
    }

    private func performShutdownCleanup() {
        isShuttingDown = true
        // 停止全局自动刷新定时器并清除回调
        registry.stopAutoRefresh()
        registry.onAutoRefreshTick = nil
        // 清理每个源的回调
        registry.sources.forEach { source in
            source.onStateChange = nil
            if let zenmux = source as? ZenmuxAPIService {
                zenmux.cleanup()
            }
        }
        dropdownMenu.delegate = nil
        dropdownMenu.removeAllItems()
        // 移除全部状态栏项
        for (id, item) in statusItems {
            item.menu = nil
            NSStatusBar.system.removeStatusItem(item)
            statusItems[id] = nil
        }
        statusBarViews.removeAll()

        if let win = settingsWindow {
            win.orderOut(nil)
            win.contentView = nil
            win.delegate = nil
            settingsWindow = nil
            settingsHostingView = nil
        }
    }
}

// MARK: - 菜单区块高度自适应

/// KVO 监听 NSHostingView 的 intrinsicContentSize 变化，
/// 数据异步返回后重算 frame 高度，避免内容被固定高度裁剪。
/// 用于各源区块。
final class MenuHostingSizeObserver: NSObject {
    private weak var hostingView: NSView?
    private weak var menu: NSMenu?
    private let menuContentWidth: CGFloat
    private var observation: NSKeyValueObservation?

    init(hostingView: NSView, menu: NSMenu, menuContentWidth: CGFloat) {
        self.hostingView = hostingView
        self.menu = menu
        self.menuContentWidth = menuContentWidth
    }

    func start() {
        observation = hostingView?.observe(\.intrinsicContentSize, options: [.new]) { [weak self] _, _ in
            // KVO 可能在任意线程触发，统一回主线程处理
            DispatchQueue.main.async { self?.syncNow() }
        }
    }

    /// 重测宿主视图高度并刷新菜单：高度变化时更新 frame。
    /// SwiftUI @State 变更（详情展开/收起）引起的 intrinsicContentSize
    /// 变化不一定被 KVO 捕获，展开回调也会主动调用本方法兼容兼保险
    func syncNow() {
        guard let view = hostingView else { return }
        let newSize = view.fittingSize
        // 仅在高度发生明显变化时更新，避免无意义的重排
        guard abs(newSize.height - view.frame.height) > 1 else { return }
        view.frame = NSRect(x: 0, y: 0, width: menuContentWidth, height: newSize.height)
        // 延迟到下一 runloop 触发菜单重排，确保 frame 更先生效
        DispatchQueue.main.async { [weak self] in
            self?.menu?.update()
        }
    }

    func stop() {
        observation?.invalidate()
        observation = nil
    }
}

// MARK: - 面板品牌 Logo（下拉面板与设置面板共用）

/// 面板侧品牌 Logo（彩色、透明底）：下拉面板区块头部与设置源卡片
/// 共用同一静态缓存，保证两处尺寸/背景效果一致
enum PanelLogo {
    /// Zenmux Logo：ZenmonitorLogo 源图去除烘焙的浅色圆角底板，保留原色
    static let zenmux: NSImage? = {
        if let icon = NSImage(named: "ZenmonitorLogo"),
           let stripped = stripLightBackgroundKeepColor(icon, lumGate: 0.72) {
            return stripped
        }
        return NSApp.applicationIconImage
    }()
}

/// 区域生长去底（保色版）：从四边透明边缘播种洪泛与外缘连通的浅色/半透明
/// 像素，并对亮度 0.88~0.97 的封闭底板区域（如触手缝隙）兜底清除；
/// 保留像素维持原色（与状态栏的单色版管线区分），最后裁剪到图案包围盒
func stripLightBackgroundKeepColor(_ image: NSImage, lumGate: CGFloat) -> NSImage? {
    // 降采样到 128px 再逐像素处理：面板显示 ≤32pt，避免启动时遍历 512² 卡顿
    let side = 128
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: side, height: side)
    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.current = ctx
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side),
                   from: .zero, operation: .sourceOver, fraction: 1)
    }
    NSGraphicsContext.restoreGraphicsState()

    let w = rep.pixelsWide, h = rep.pixelsHigh
    guard w > 2, h > 2 else { return nil }

    var lum = [CGFloat](repeating: 0, count: w * h)
    var alpha = [CGFloat](repeating: 0, count: w * h)
    readPixelArrays(rep, w: w, h: h, lum: &lum, alpha: &alpha)

    // 种子：四边上 alpha≈0 的像素
    var isBG = [Bool](repeating: false, count: w * h)
    var queue: [Int] = []
    func seed(_ x: Int, _ y: Int) {
        let i = y * w + x
        if !isBG[i] && alpha[i] < 0.05 { isBG[i] = true; queue.append(i) }
    }
    for x in 0..<w { seed(x, 0); seed(x, 1); seed(x, h - 2); seed(x, h - 1) }
    for y in 0..<h { seed(0, y); seed(1, y); seed(w - 2, y); seed(w - 1, y) }

    // 生长：亮度高于门槛、或半透明（阴影/抗锯齿带）的相邻像素视为背景
    var head = 0
    while head < queue.count {
        let i = queue[head]; head += 1
        let x = i % w, y = i / w
        for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
            let nx = x + dx, ny = y + dy
            guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
            let ni = ny * w + nx
            if !isBG[ni] && (lum[ni] > lumGate || alpha[ni] < 0.5) {
                isBG[ni] = true
                queue.append(ni)
            }
        }
    }

    // 清除：背景 + 封闭浅色底板置透明；其余保留原色
    var removed = isBG
    for i in 0..<(w * h) where !isBG[i] && lum[i] > 0.88 && lum[i] <= 0.97 {
        removed[i] = true
    }
    rewritePixels(rep, w: w, h: h) { i in removed[i] ? 0 : nil }

    // 裁剪到图案包围盒，去除图标设计的四周留白
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h {
        for x in 0..<w where !removed[y * w + x] && alpha[y * w + x] > 0.05 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
    guard maxX >= minX, maxY >= minY, let cg = rep.cgImage else {
        let out = NSImage(size: NSSize(width: w, height: h))
        out.addRepresentation(rep)
        return out
    }
    let pad = 1
    let cropRect = CGRect(
        x: max(0, minX - pad), y: max(0, minY - pad),
        width: min(w, maxX + pad + 1) - max(0, minX - pad),
        height: min(h, maxY + pad + 1) - max(0, minY - pad)
    )
    guard let cropped = cg.cropping(to: cropRect) else {
        let out = NSImage(size: NSSize(width: w, height: h))
        out.addRepresentation(rep)
        return out
    }
    return NSImage(cgImage: cropped, size: NSSize(width: cropRect.width, height: cropRect.height))
}

// MARK: - 像素级处理工具（性能优化：位图字节缓冲直接读写，
// 避免 colorAt/setColor 逐像素分配 NSColor 对象造成内存尖峰）

/// 读取位图像素到亮度/透明度数组（ premultiplied RGBA 字节布局）
@MainActor
private func readPixelArrays(_ rep: NSBitmapImageRep, w: Int, h: Int,
                             lum: inout [CGFloat], alpha: inout [CGFloat]) {
    guard let base = rep.bitmapData else { return }
    let bpp = rep.bitsPerPixel / 8
    var idx = 0
    for y in 0..<h {
        var p = base + y * rep.bytesPerRow
        for _ in 0..<w {
            let a = CGFloat(p[3]) / 255
            alpha[idx] = a
            if a > 0 {
                lum[idx] = (0.299 * CGFloat(p[0]) + 0.587 * CGFloat(p[1]) + 0.114 * CGFloat(p[2])) / 255
            }
            p += bpp
            idx += 1
        }
    }
}

/// 按 keepAlpha 数组重写位图（颜色置黑，仅保留 alpha；未命中谓词的像素不动）
@MainActor
private func rewritePixels(_ rep: NSBitmapImageRep, w: Int, h: Int,
                           keepAlpha: (Int) -> CGFloat?) {
    guard let base = rep.bitmapData else { return }
    let bpp = rep.bitsPerPixel / 8
    var idx = 0
    for y in 0..<h {
        var p = base + y * rep.bytesPerRow
        for _ in 0..<w {
            if let a = keepAlpha(idx) {
                let byte = UInt8(min(max(a, 0), 1) * 255)
                p[0] = 0; p[1] = 0; p[2] = 0; p[3] = byte
            }
            p += bpp
            idx += 1
        }
    }
}

// MARK: - 状态栏渲染视图协议

/// 可离屏渲染状态栏内容的视图（双进度条视图 / 余额文本视图）
@MainActor
protocol StatusItemRenderable: NSView {
    func renderedImage() -> NSImage
}

/// 共享的 2x 位图渲染：把视图 draw() 输出为状态栏用 NSImage。
/// isTemplate 固定 false：内容已按明暗外观直接绘制为目标颜色，
/// 交给系统 tinting 反会把透明区填实。
@MainActor
func renderStatusBarBitmap(of view: NSView, size: NSSize) -> NSImage {
    // 同步 frame：draw() 内部用 bounds 布局，frame 必须与位图尺寸一致，
    // 否则内容会画到位图之外（历史 Logo 细条 bug 的根因）
    view.frame = NSRect(origin: .zero, size: size)
    let bounds = NSRect(origin: .zero, size: size)

    // 手动创建 2x 像素位图（rep.size 以点为单位），绘制天然 2x 密度；
    // 不叠加 context 缩放，避免与位图自身倍率双重放大导致裁切错位
    let scale: CGFloat = 2
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width * scale),
        pixelsHigh: Int(size.height * scale),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return NSImage(size: size) }
    rep.size = size

    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
        NSGraphicsContext.current = ctx
        view.draw(bounds)
    }
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: size)
    image.addRepresentation(rep)
    // 模板图（DEVELOPMENT.md §5.1 双屏自适应方案）：内容统一画纯黑+alpha，
    // 系统按「状态项所在菜单栏屏幕」的外观独立 tint（每屏各有渲染管线），
    // 浅色屏映射为黑色、深色屏自动白色，多显示器独立外观无需任何手动判定
    image.isTemplate = true
    return image
}

// MARK: - 菜单栏自定义绘制视图（配额型双进度条）

final class StatusBarView: NSView, StatusItemRenderable {
    weak var registry: SourceRegistry?
    /// 指定渲染的配额源；解析失败时不回退其他源（见 resolvedQuota 注释）
    weak var targetSource: (any MonitoredSource)?
    /// 无数据时是否回退绘制 App Logo（仅 Zenmux 项启用）
    var showsLogoFallback = false
    /// 强制只画 Logo（兜底状态栏项用：所有源开关关闭时
    /// 仍保留一个可点击入口，让用户能重新打开设置）
    var forceLogo = false
    /// 进度条左侧绘制源标识小 Logo（Kimi 项专用）：
    /// 两个配额源的双进度条样式完全相同，无标识时无法区分，
    /// 容易被误认为内容串扰/复制
    var showsSourceBadge = false
    /// 是否绘制百分比文字（Zenmux 保留；Kimi 关闭以缩减横向占用）
    var showsPercentText = true

    private static let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .regular)
    private static let pausedFont = NSFont.systemFont(ofSize: 7)
    private static let normalLeadingInset: CGFloat = 1.2
    private static let normalTrailingInset: CGFloat = 0.2
    private static let barTextGap: CGFloat = 0.4
    /// 源标识徽章占位宽（Kimi Logo 高 8pt 按宽高比展开 + 边距）
    private static let badgeLeading: CGFloat = 12
    /// 徽章 Logo 绘制高度
    private static let badgeLogoHeight: CGFloat = 8

    private static let percentRightPadding: CGFloat = {
        "0".size(withAttributes: [.font: StatusBarView.percentFont]).width * 0.35
    }()

    private static let percentTextReserveWidth: CGFloat = {
        max(
            "99.9%".size(withAttributes: [.font: StatusBarView.percentFont]).width,
            "100%".size(withAttributes: [.font: StatusBarView.percentFont]).width
        ) + StatusBarView.percentRightPadding
    }()

    private struct Palette {
        let barBackground: NSColor
        let pausedBackground: NSColor
        let pausedFill: NSColor
        let lowUsage: NSColor
        let midUsage: NSColor
        let highUsage: NSColor
        let primaryText: NSColor
        let secondaryText: NSColor
    }

    override var intrinsicContentSize: NSSize {
        // 无配额数据时仅画 Logo：宽度按剪影宽高比自适应，高度占满菜单栏
        if showsLogo {
            let h: CGFloat = Self.logoDrawHeight
            let aspect = Self.appLogo.map { $0.size.width / max($0.size.height, 1) } ?? 1
            return NSSize(width: max(22, (h * aspect).rounded() + 2), height: 22)
        }
        // 不画百分比文字时（徽章源：Kimi/智谱/方舟/Tavily/OpenCode）：
        // 宽度 = 徽章占位 + 进度条；进度条区 24→22pt（再缩短 ~9%，约 10%），
        // 减少徽章源菜单栏横向占用（Zenmux 不受影响）
        if !showsPercentText {
            return NSSize(width: Self.badgeLeading + 22, height: 22)
        }
        // 带源标识徽章时宽度相应加宽
        return NSSize(width: 49 + (showsSourceBadge ? Self.badgeLeading : 0), height: 22)
    }

    /// 当前解析出的配额快照：只读绑定的 targetSource。
    /// 不再回退 registry.primaryQuotaSource——隐式回退会让视图在
    /// 绑定失效时渲染其他源的数据（串扰唯一残留路径，已根除）；
    /// 兜底项（targetSource 为 nil）由 showsLogo 提前短路，不受影响
    private var resolvedQuota: (source: any MonitoredSource, snapshot: QuotaSnapshot)? {
        guard let source = targetSource,
              let snapshot = source.snapshot,
              case .quota(let quotaSnapshot) = snapshot,
              quotaSnapshot.windows.count >= 1 else {
            return nil
        }
        return (source, quotaSnapshot)
    }

    /// 是否处于「仅显示 Logo」状态：强制 Logo（兜底项），或
    /// 指定源无可用数据且允许回退时（未配置 Key / 尚未加载 / 请求失败）
    private var showsLogo: Bool {
        forceLogo || (showsLogoFallback && resolvedQuota == nil)
    }

    func renderedImage() -> NSImage {
        renderStatusBarBitmap(of: self, size: intrinsicContentSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // 仅 Logo 状态（兜底项 forceLogo / Zenmux 无数据回退）：
        // 必须先于 resolvedQuota 判定——否则 targetSource 为 nil 的兜底视图
        // 会回退到 primaryQuotaSource，把别的源的进度条画进 Logo 位图
        if showsLogo {
            drawLogo()
            return
        }

        // 读取配额快照；无可用数据时什么都不画
        guard let resolved = resolvedQuota else {
            return
        }
        let source = resolved.source
        let quotaSnapshot = resolved.snapshot

        // Zenmux 特有：检查暂停状态（通过协议扩展或类型判断）
        if let zenmux = source as? ZenmuxAPIService, zenmux.isPaused {
            drawPaused(quotaSnapshot)
            return
        }

        let palette = currentPalette
        let layout = normalLayoutMetrics

        // 源标识徽章（Kimi 项）：与 Zenmux 同款式双进度条的区分标记
        if showsSourceBadge {
            drawSourceBadge(palette: palette)
        }

        let barH: CGFloat = 4.5
        let spacing: CGFloat = 4
        let topY = bounds.height - barH - 5
        let bottomY = topY - barH - spacing
        let corner: CGFloat = 2.25

        // 窗口进度条：双窗口源（5h 在上、7d 在下）；单窗口源（如 Tavily 仅 1M）
        // 居中绘制单条，防 windows[1] 越界
        let windows = quotaSnapshot.windows
        if windows.count >= 2 {
            drawBar(x: layout.barX, y: topY, width: layout.barWidth, height: barH,
                    pct: windows[0].pct, radius: corner, palette: palette)
            drawBar(x: layout.barX, y: bottomY, width: layout.barWidth, height: barH,
                    pct: windows[1].pct, radius: corner, palette: palette)
        } else {
            drawBar(x: layout.barX, y: topY - (barH + spacing) / 2,
                    width: layout.barWidth, height: barH,
                    pct: windows[0].pct, radius: corner, palette: palette)
        }

        // 徽章类源（Kimi/智谱/方舟/Tavily/OpenCode）不画百分比文字，仅保留进度条以缩减横向占用
        guard showsPercentText else { return }

        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: Self.percentFont,
            .foregroundColor: palette.primaryText
        ]
        if windows.count >= 2 {
            drawPercent(text: percentStr(windows[0].pct),
                    rightEdge: layout.textRightEdge, barRightEdge: layout.barRightEdge,
                    barY: topY, barH: barH, attrs: textAttrs)
            drawPercent(text: percentStr(windows[1].pct),
                    rightEdge: layout.textRightEdge, barRightEdge: layout.barRightEdge,
                    barY: bottomY, barH: barH, attrs: textAttrs)
        } else {
            drawPercent(text: percentStr(windows[0].pct),
                    rightEdge: layout.textRightEdge, barRightEdge: layout.barRightEdge,
                    barY: topY - (barH + spacing) / 2, barH: barH, attrs: textAttrs)
        }
    }

    private func drawPaused(_ snapshot: QuotaSnapshot) {
        let palette = currentPalette
        let layout = pausedLayoutMetrics
        let barH: CGFloat = 4.5
        let topY = bounds.height - barH - 5
        let bottomY = topY - barH - 2

        let windows = snapshot.windows
        drawDimmedBar(x: layout.barX, y: topY, width: layout.barWidth, height: barH,
                      pct: windows[0].pct, palette: palette)
        if windows.count >= 2 {
            drawDimmedBar(x: layout.barX, y: bottomY, width: layout.barWidth, height: barH,
                          pct: windows[1].pct, palette: palette)
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.pausedFont,
            .foregroundColor: palette.secondaryText
        ]
        "⏸".draw(at: NSPoint(x: layout.textX, y: bottomY - 1), withAttributes: attrs)
    }

    private func drawDimmedBar(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                               pct: Double, palette: Palette) {
        let barRect = NSRect(x: x, y: y, width: width, height: height)
        let bgPath = NSBezierPath(roundedRect: barRect, xRadius: 2, yRadius: 2)
        palette.pausedBackground.setFill()
        bgPath.fill()

        let clamped = max(0, min(pct, 1))
        let fw = width * CGFloat(clamped)
        guard fw > 0.5 else { return }

        NSGraphicsContext.saveGraphicsState()
        bgPath.addClip()
        let fillRect = NSRect(x: x, y: y, width: fw, height: height)
        palette.pausedFill.setFill()
        NSBezierPath(rect: fillRect).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func percentStr(_ pct: Double) -> String {
        let percent = (max(0, min(pct, 1)) * 1000).rounded() / 10
        // 有消耗但不足 1% 时显示 <1%，避免取整为 0% 的误导
        if percent > 0 && percent < 1 { return "<1%" }
        if percent == 0 || percent == 100 {
            return String(format: "%.0f%%", percent)
        }
        return String(format: "%.1f%%", percent)
    }

    private func drawPercent(text: String, rightEdge: CGFloat, barRightEdge: CGFloat, barY: CGFloat, barH: CGFloat,
                             attrs: [NSAttributedString.Key: Any]) {
        let size = text.size(withAttributes: attrs)
        let y = barY + (barH - size.height) / 2
        let idealX = rightEdge - size.width
        let minX = barRightEdge + Self.barTextGap
        let drawX = max(minX, min(idealX, bounds.maxX - size.width))
        text.draw(at: NSPoint(x: drawX, y: y), withAttributes: attrs)
    }

    /// Logo 绘制高度：菜单栏约 24pt，19pt 接近上限且留有呼吸空间
    private static let logoDrawHeight: CGFloat = 19

    /// 无配额数据时的占位：居中绘制 App Logo（已抠去底板并裁剪到剪影包围盒）
    private func drawLogo() {
        // 黑色剪影 + 模板 tint：深/浅色菜单栏由系统自动映射，无需反色版
        guard let icon = Self.appLogo else { return }
        // 按宽高比适配，高度占满可用区域
        let h = Self.logoDrawHeight
        let w = h * icon.size.width / max(icon.size.height, 1)
        let rect = NSRect(
            x: (bounds.width - w) / 2,
            y: (bounds.height - h) / 2,
            width: w,
            height: h
        )
        NSGraphicsContext.saveGraphicsState()
        icon.draw(in: rect, from: NSRect(origin: .zero, size: icon.size),
                  operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// App Logo 缓存：优先用 Asset Catalog 中的 ZenmonitorLogo（源自 appicon-512.png），
    /// 加载后抠去图标自带的浅灰圆角底板，只留章鱼剪影；失败时逐级回退。
    /// 注意：不能直接用 AppIcon.icns —— 其内部位图为旧式 8-bit 遮罩格式，
    /// 转 RGBA 后全图不透明纯黑，无法逐像素处理。
    private static let appLogo: NSImage? = {
        if let icon = NSImage(named: "ZenmonitorLogo"),
           let stripped = floodStripBackground(icon, lumGate: 0.72) {
            return stripped
        }
        if let icon = NSApp.applicationIconImage {
            return icon
        }
        return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }()

    /// 区域生长去背景：从图像四周透明边缘出发，洪泛所有与外缘连通的
    /// 浅色/半透明像素（图标底板、投影、抗锯齿带），仅保留不与外缘
    /// 连通的深色图案。比全局亮度阈值更稳：深色图案内部的亮色细节
    /// （如白色眼睛）因不与外缘连通而完整保留。
    private static func floodStripBackground(_ image: NSImage, lumGate: CGFloat) -> NSImage? {
        // 先降采样到 128px 再逐像素处理：菜单栏仅显示 16pt，
        // 避免启动时遍历 512² 像素产生可感知卡顿
        let side = 128
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side),
                       from: .zero, operation: .sourceOver, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()

        let w = rep.pixelsWide, h = rep.pixelsHigh
        guard w > 2, h > 2 else { return nil }

        var lum = [CGFloat](repeating: 0, count: w * h)
        var alpha = [CGFloat](repeating: 0, count: w * h)
        readPixelArrays(rep, w: w, h: h, lum: &lum, alpha: &alpha)

        // 种子：四边上 alpha≈0 的像素（圆角外的透明区）
        var isBG = [Bool](repeating: false, count: w * h)
        var queue: [Int] = []
        func seed(_ x: Int, _ y: Int) {
            let i = y * w + x
            if !isBG[i] && alpha[i] < 0.05 { isBG[i] = true; queue.append(i) }
        }
        for x in 0..<w { seed(x, 0); seed(x, 1); seed(x, h - 2); seed(x, h - 1) }
        for y in 0..<h { seed(0, y); seed(1, y); seed(w - 2, y); seed(w - 1, y) }

        // 生长：亮度高于门槛、或半透明（阴影/抗锯齿带）的相邻像素视为背景；
        // 图案为高 alpha 低亮度，不会被侵入
        var head = 0
        while head < queue.count {
            let i = queue[head]; head += 1
            let x = i % w, y = i / w
            for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                let ni = ny * w + nx
                if !isBG[ni] && (lum[ni] > lumGate || alpha[ni] < 0.5) {
                    isBG[ni] = true
                    queue.append(ni)
                }
            }
        }

        // 清除背景像素 + 图案重着色：
        // 1) 生长标记的背景置透明；
        // 2) 未被生长覆盖的残留浅色像素（触手围合的封闭底板区域，
        //    不与外缘连通，实测亮度 0.93~0.97）按亮度门槛补充清除，
        //    否则菜单栏里出现灰白块；门槛 0.97 同时保留白色眼睛
        //    等高亮细节（亮度≈1.0）；
        // 3) 保留像素置纯黑（菜单栏单色风格，深色模式经反色得纯白）
        // 字节缓冲重写（避免逐像素 NSColor 分配）：背景/封闭底板置透明，
        // >0.97 高亮细节保留原 alpha，其余保留像素置纯黑（模板 tint 深色模式自动变白）
        rewritePixels(rep, w: w, h: h) { i in
            if isBG[i] { return 0 }
            if lum[i] > 0.97 { return alpha[i] }
            if lum[i] > 0.88 { return 0 }
            return alpha[i]
        }

        // 裁剪到图案包围盒：去掉图标设计的四周留白，
        // 让小尺寸绘制时剪影尽可能占满可用区域
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where !isBG[y * w + x] && alpha[y * w + x] > 0.05 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY, let cg = rep.cgImage else {
            let out = NSImage(size: NSSize(width: w, height: h))
            out.addRepresentation(rep)
            return out
        }
        let pad = 1
        let cropRect = CGRect(
            x: max(0, minX - pad), y: max(0, minY - pad),
            width: min(w, maxX + pad + 1) - max(0, minX - pad),
            height: min(h, maxY + pad + 1) - max(0, minY - pad)
        )
        guard let cropped = cg.cropping(to: cropRect) else {
            let out = NSImage(size: NSSize(width: w, height: h))
            out.addRepresentation(rep)
            return out
        }
        return NSImage(cgImage: cropped, size: NSSize(width: cropRect.width, height: cropRect.height))
    }

    /// Logo 白色版已废弃：模板 tint 方案下无需反色缓存（历史 CoreImage 反色实现已随方案回归移除）

    /// 源标识徽章图（单色剪影，交模板 tint）；nil 时回退 Kimi Logo。
    /// 由 AppDelegate 按源注入（Kimi / 火山方舟等）
    var badgeImage: NSImage?

    /// 源标识徽章：品牌 Logo 单色剪影（呼应设置面板/下拉面板的品牌形象），
    /// 黑色剪影交给模板 tint，随所在屏幕菜单栏外观自动黑/白
    private func drawSourceBadge(palette: Palette) {
        // 黑色剪影 + 模板 tint，同 drawLogo
        guard let icon = badgeImage ?? Self.kimiBadgeLogo else { return }
        let h = Self.badgeLogoHeight
        let w = min(h * icon.size.width / max(icon.size.height, 1), Self.badgeLeading - 2)
        let rect = NSRect(
            x: (Self.badgeLeading - w) / 2,
            y: (bounds.height - h) / 2,
            width: w,
            height: h
        )
        NSGraphicsContext.saveGraphicsState()
        icon.draw(in: rect, from: NSRect(origin: .zero, size: icon.size),
                  operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Kimi 徽章 Logo 缓存：KimiLogo 资源经通用单色化管线处理（去底 + 置黑），
    /// 处理失败时回退到四角星形矢量绘制，保证标识始终存在
    static let kimiBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "KimiLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// 火山方舟徽章 Logo 缓存：VolcanoArkLogo 单色化（去底 + 置黑），
    /// 处理失败时回退四角星形矢量图
    static let arkBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "VolcanoArkLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// 智谱 GLM 徽章 Logo 缓存：ZhipuLogo 单色化（去底 + 置黑），
    /// 处理失败时回退四角星形矢量图
    static let zhipuBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "ZhipuLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// Tavily 徽章 Logo 缓存：TavilyLogo 单色化（去底 + 置黑），
    /// 处理失败时回退四角星形矢量图
    static let tavilyBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "TavilyLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// OpenCode 徽章 Logo 缓存：OpenCodeLogo 单色化（去底 + 置黑），
    /// 处理失败时回退四角星形矢量图
    static let openCodeBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "OpenCodeLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// StepFun 徽章 Logo 缓存：StepFunLogo 单色化（去底 + 置黑），
    /// 处理失败时回退四角星形矢量图
    static let stepFunBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "StepFunLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// 千问徽章 Logo 缓存：QianwenLogo 单色化（去底 + 置黑），
    /// 处理失败时回退四角星形矢量图
    static let qianwenBadgeLogo: NSImage? = {
        if let icon = NSImage(named: "QianwenLogo"),
           let mono = makeMonochromeSilhouette(icon) {
            return mono
        }
        return sparkleFallbackImage
    }()

    /// Kimi 徽章白色版已废弃（模板 tint 方案，同 appLogoInverted）

    /// 通用单色化：降采样 → 区域生长去底 → 亮度兜底清残留 → 置纯黑 → 包围盒裁剪。
    /// 与 appLogo 同一套已验证的管线，抽为静态方法供两个 Logo 复用
    private static func makeMonochromeSilhouette(_ image: NSImage) -> NSImage? {
        floodStripBackground(image, lumGate: 0.72)
    }

    /// 四角星形回退图（KimiLogo 资源处理失败时启用）
    private static let sparkleFallbackImage: NSImage? = {
        let side: CGFloat = 16
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(side * 2), pixelsHigh: Int(side * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        rep?.size = NSSize(width: side, height: side)
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            let center = NSPoint(x: side / 2, y: side / 2)
            let radius: CGFloat = 7
            let inner = radius * 0.40
            let diag = inner * 0.707
            let outer: [NSPoint] = [
                NSPoint(x: center.x, y: center.y + radius),
                NSPoint(x: center.x + radius, y: center.y),
                NSPoint(x: center.x, y: center.y - radius),
                NSPoint(x: center.x - radius, y: center.y),
            ]
            let innerPts: [NSPoint] = [
                NSPoint(x: center.x + diag, y: center.y + diag),
                NSPoint(x: center.x + diag, y: center.y - diag),
                NSPoint(x: center.x - diag, y: center.y - diag),
                NSPoint(x: center.x - diag, y: center.y + diag),
            ]
            let path = NSBezierPath()
            path.move(to: outer[0])
            for i in 0..<4 {
                path.line(to: innerPts[i])
                path.line(to: outer[(i + 1) % 4])
            }
            path.close()
            NSColor.black.setFill()
            path.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: NSSize(width: side, height: side))
        out.addRepresentation(rep)
        return out
    }()

    private func drawBar(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                         pct: Double, radius: CGFloat, palette: Palette) {
        let barRect = NSRect(x: x, y: y, width: width, height: height)
        let bgPath = NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius)

        // 1. 背景层
        palette.barBackground.setFill()
        bgPath.fill()

        // 2. 填色层：用背景路径裁剪，填色自然继承左/右圆角
        let clamped = max(0, min(pct, 1))
        let fw = width * CGFloat(clamped)
        guard fw > 0.5 else { return }

        let color: NSColor
        if pct > 0.8 { color = palette.highUsage }
        else if pct > 0.5 { color = palette.midUsage }
        else { color = palette.lowUsage }

        NSGraphicsContext.saveGraphicsState()
        bgPath.addClip()
        let fillRect = NSRect(x: x, y: y, width: fw, height: height)
        color.setFill()
        NSBezierPath(rect: fillRect).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private var currentPalette: Palette {
        // 模板图方案：统一纯黑墨水+alpha 变体，最终 isTemplate=true
        // 由系统按所在屏幕菜单栏外观 tint（见 renderStatusBarBitmap 注释），
        // 不再手动区分明暗（手动方案在每屏独立外观下无法取到正确值）
        let ink = NSColor.black
        return Palette(
            barBackground: ink.withAlphaComponent(0.18),
            pausedBackground: ink.withAlphaComponent(0.12),
            pausedFill: ink.withAlphaComponent(0.28),
            lowUsage: ink.withAlphaComponent(0.58),
            midUsage: ink.withAlphaComponent(0.76),
            highUsage: ink.withAlphaComponent(0.94),
            primaryText: ink,
            secondaryText: ink.withAlphaComponent(0.55)
        )
    }

    private var normalLayoutMetrics: (barX: CGFloat, barWidth: CGFloat, barRightEdge: CGFloat, textRightEdge: CGFloat) {
        // 带源标识徽章时整体右移，给徽章让位
        let leadingInset = Self.normalLeadingInset + (showsSourceBadge ? Self.badgeLeading : 0)
        let trailingInset = Self.normalTrailingInset
        let gap = Self.barTextGap
        // 不画百分比文字时（Kimi）：不预留文字宽度，进度条拉到右缘，缩减横向占用
        let textWidth = showsPercentText ? Self.percentTextReserveWidth : 0
        let textRightEdge = bounds.width - trailingInset
        let textX = textRightEdge - textWidth
        let barWidth = max(13, textX - gap - leadingInset)
        let barRightEdge = leadingInset + barWidth
        return (leadingInset, barWidth, barRightEdge, textRightEdge)
    }

    private var pausedLayoutMetrics: (barX: CGFloat, barWidth: CGFloat, textX: CGFloat) {
        let leadingInset: CGFloat = 4
        let trailingInset: CGFloat = 4
        let gap: CGFloat = 5
        let textWidth: CGFloat = 7
        let textX = bounds.width - trailingInset - textWidth
        let barWidth = max(18, textX - gap - leadingInset)
        return (leadingInset, barWidth, textX)
    }
}

// MARK: - DeepSeek 状态栏文本视图（余额型）

/// DeepSeek 状态栏视图：紧凑余额文本（如 "¥123.45"），
/// monospacedDigit 字体，无进度条，宽度随数字自适应
final class DeepSeekBalanceStatusView: NSView, StatusItemRenderable {
    weak var source: DeepSeekAPIService?

    private static let balanceFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let horizontalInset: CGFloat = 2

    private var balanceText: String? {
        guard let info = source?.balanceData?.balance_infos.first else { return nil }
        return info.symbol + String(format: "%.2f", info.total)
    }

    override var intrinsicContentSize: NSSize {
        let width = (balanceText ?? "")
            .size(withAttributes: [.font: Self.balanceFont]).width
        return NSSize(width: ceil(width) + Self.horizontalInset * 2, height: 22)
    }

    func renderedImage() -> NSImage {
        renderStatusBarBitmap(of: self, size: intrinsicContentSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let text = balanceText else { return }
        // 模板图方案：统一纯黑绘制，系统按所在屏幕菜单栏外观 tint
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.balanceFont,
            .foregroundColor: NSColor.black
        ]
        let size = text.size(withAttributes: attrs)
        let y = (bounds.height - size.height) / 2
        text.draw(at: NSPoint(x: Self.horizontalInset, y: y), withAttributes: attrs)
    }
}

// MARK: - 菜单全局 Header 视图

/// 全局 Header：左侧 App 名与更新时间，右侧集中刷新、设置、退出操作。
struct MenuGlobalHeaderView: View {
    let registry: SourceRegistry
    let onSettings: () -> Void
    let onRefresh: () -> Void
    let onQuit: () -> Void
    let isRefreshing: Bool
    let isShuttingDown: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Text("Zenmonitor")
                    .font(.subheadline.weight(.semibold))
                if let updated = registry.latestUpdateTime {
                    Text("· \(relativeTime(updated))")
                        .font(.caption)
                        .foregroundStyle(MenuPalette.secondary)
                }
            }
            .lineLimit(1)

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                headerButton(
                    title: "刷新所有监控源",
                    disabled: isRefreshing || isShuttingDown,
                    action: onRefresh
                ) {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(MenuPalette.secondary)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                    }
                }

                headerButton(
                    title: "打开设置",
                    disabled: isShuttingDown,
                    action: onSettings
                ) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                }

                Divider()
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 2)

                headerButton(
                    title: "退出 Zenmonitor",
                    disabled: isShuttingDown,
                    action: onQuit
                ) {
                    Image(systemName: "power")
                        .font(.system(size: 13, weight: .medium))
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .menuSurface()
    }

    private func headerButton<Content: View>(
        title: String,
        disabled: Bool,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .foregroundStyle(disabled ? MenuPalette.tertiary : MenuPalette.primary)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(MenuPalette.card)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(title)
        .accessibilityLabel(title)
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return "\(seconds)秒前" }
        if seconds < 3600 { return "\(seconds / 60)分前" }
        return "\(seconds / 3600)时前"
    }
}

// MARK: - 源配额区块

/// 配额型源（Zenmux）的菜单区块：标题 + 状态 + 进度条列表 + 指标卡片
struct SourceQuotaSection: View {
    let source: any MonitoredSource
    let snapshot: QuotaSnapshot

    /// 次要详情展开状态：仅当前菜单会话有效，菜单每次打开重建时自动回到折叠
    @State private var expanded = false

    /// 展开/收起切换回调：AppDelegate 据此延时强制重测菜单项高度
    /// （SwiftUI 状态变更不一定触发宿主视图 KVO）
    var onToggleDetails: (() -> Void)?

    /// 仅 Zenmux 与 Tavily 区块支持折叠次要信息（extraMetrics / flows / USD 明细）；
    /// Kimi 等其余配额源保持原有完整展示，不受影响（Tavily 端点限流严格，
    /// 默认折叠减少视觉噪音，与 Zenmux 交互一致）
    private var isCollapsible: Bool { source.sourceID == "zenmux" || source.sourceID == "tavily" }

    /// 面板区块品牌 Logo 尺寸分档（ViewBuilder 内不便多语句分支，抽为函数）
    private func panelLogoSize(for sourceID: String) -> CGFloat {
        switch sourceID {
        case "deepseek":      return 24
        case "tavily":        return 22
        case "zhipu", "ark":  return 20
        case "kimi":          return 18
        case "stepfun":       return 18
        case "qianwen":       return 20
        default:              return 20
        }
    }

    /// 次要详情是否可见（非折叠源恒为 true）
    private var showDetails: Bool { !isCollapsible || expanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 源头部：Logo + 名称 + 状态 + 展开/收起入口（统一为一行）
            HStack(spacing: 8) {
                if let logoName = source.logoImageName {
                    // 按源分档：DeepSeek 24；Tavily 22；智谱/火山方舟 20；Kimi 图形视觉占比大取 18。
                    // scaledToFit 保证在 frame 内等比居中，不偏移不拉伸
                    Image(logoName)
                        .resizable()
                        .scaledToFit()
                        .frame(width: panelLogoSize(for: source.sourceID),
                               height: panelLogoSize(for: source.sourceID))
                } else if let logo = PanelLogo.zenmux {
                    Image(nsImage: logo)
                        .resizable()
                        .frame(width: 26, height: 26)
                }

                // 名称
                Text(snapshot.title)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                // 状态点 + 状态文字
                HStack(spacing: 5) {
                    Circle()
                        .fill(snapshot.status.color)
                        .frame(width: 6, height: 6)
                    Text(snapshot.status.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // 展开/收起入口（仅 Zenmux）：紧凑 chevron，替代原底部行按钮，
                // 省一整行垂直高度；折叠朝右、展开朝下，直觉一致
                if isCollapsible {
                    Button {
                        expanded.toggle()
                        onToggleDetails?()
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "收起详情" : "展开详情")
                }
            }

            // 配额窗口列表（5h / 7d / ...）；折叠时隐藏 flows/USD 文本，
            // 保留进度条/百分比/重置时间；本列表是收尾元素时（无指标卡或折叠态）
            // 保留底部间距，避免内层卡片与外框底边贴齐产生双层边框叠压
            VStack(spacing: 6) {
                ForEach(Array(snapshot.windows.enumerated()), id: \.offset) { _, window in
                    QuotaRow(
                        label: window.label,
                        icon: window.icon,
                        pct: window.pct,
                        usedText: window.usedText,
                        usedUSDText: window.usedUSDText,
                        resetsAt: window.resetsAt,
                        windowDuration: window.windowDuration,
                        projectedPct: window.projectedPct,
                        showDetails: showDetails,
                        percentText: window.percentText
                    )
                }
            }

            // 补充指标（月度上限 / 汇率 / 数据完整性）；去卡片化，保留全部字段。
            if !snapshot.extraMetrics.isEmpty && showDetails {
                if snapshot.extraMetrics.count == 1, let metric = snapshot.extraMetrics.first {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Label(metric.title, systemImage: metric.icon)
                                .font(.caption)
                                .foregroundStyle(metric.tint)
                            Spacer(minLength: 8)
                            Text(metric.value)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(MenuPalette.primary)
                        }
                        if !metric.detail.isEmpty {
                            Text(metric.detail)
                                .font(.caption2)
                                .foregroundStyle(MenuPalette.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(Array(snapshot.extraMetrics.enumerated()), id: \.offset) { index, metric in
                            compactMetricCard(
                                title: metric.title,
                                value: metric.value,
                                detail: metric.detail,
                                icon: metric.icon,
                                tint: metric.tint
                            )
                            if index < snapshot.extraMetrics.count - 1 {
                                Divider()
                                    .frame(height: 30)
                            }
                        }
                    }
                }
            }
        }
        .menuCard()
        .menuSurface()
    }

    private func compactMetricCard(title: String, value: String, detail: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(tint)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MenuPalette.primary)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(MenuPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 配额行（纯渲染器）

struct QuotaRow: View {
    let label: String
    let icon: String
    let pct: Double
    let usedText: String
    let usedUSDText: String?
    let resetsAt: Date?
    let windowDuration: TimeInterval
    /// 预测占比：若上游窗口用满，本窗口将达到的占比 [0,1]。
    /// 仅 7d 行传入；nil 表示不渲染预测阴影。
    var projectedPct: Double? = nil
    /// 次要明细（flows / USD）是否可见；折叠时仅保留重置时间，行高不变
    var showDetails: Bool = true
    /// 百分比自定义文本（整数粒度源提供整数格式）；nil 时用默认两位小数
    var percentText: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // 单行额度矩阵：标签 | 重置时间 | 进度条 | 百分比。
            // 所有源共享固定列宽，视觉节奏一致，同时把每行高度压到最低。
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                    Text(label)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(MenuPalette.secondary)
                .frame(width: 48, alignment: .leading)

                Text(resetsAt.map(formatReset) ?? "")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(MenuPalette.tertiary)
                    .frame(width: 66, alignment: .leading)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(MenuPalette.border)
                            .frame(height: 6)

                        if let proj = projectedPct {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(UsagePalette.color(for: proj).opacity(0.22))
                                .frame(width: max(0, geo.size.width * proj), height: 6)
                        }

                        RoundedRectangle(cornerRadius: 2)
                            .fill(progressColor)
                            .frame(width: max(0, geo.size.width * pct), height: 6)
                    }
                    .overlay(alignment: .topLeading) {
                        if let reset = resetsAt {
                            TimeMarkerTriangle(
                                resetsAt: reset,
                                windowDuration: windowDuration,
                                color: progressColor,
                                trackWidth: geo.size.width
                            )
                            .frame(height: 5)
                            .offset(y: 6)
                        }
                    }
                }
                .frame(height: 6)

                Text(percentText ?? percentDisplay)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(progressColor)
                    .frame(width: 56, alignment: .trailing)
            }

            // flows / USD 仅在展开且有明细时作为第二行出现。
            if showDetails, let usdText = usedUSDText {
                HStack {
                    Text(usedText)
                        .font(.caption)
                        .foregroundStyle(MenuPalette.secondary)
                    Spacer()
                    Text(usdText)
                        .font(.caption)
                        .foregroundStyle(MenuPalette.tertiary)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }

    /// 重置时间保留日期与时刻，去掉可由日期推导的星期缩写。
    private static let resetFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    private func formatReset(_ date: Date) -> String {
        Self.resetFmt.string(from: date)
    }

    private var progressColor: Color {
        UsagePalette.color(for: pct)
    }

    /// 百分比展示：0 < pct < 1 显示 "<1%"，其余保留两位小数
    private var percentDisplay: String {
        let percent = pct * 100
        if percent > 0 && percent < 1 { return "<1%" }
        return String(format: "%.2f%%", percent)
    }
}

// MARK: - 时间进度三角形（进度条下方指示标记）

/// 紧贴进度条下方的小三角形，水平位置 = 当前时间在滚动周期内的占比，
/// 颜色跟随进度条用量色。不占据布局空间（由 overlay + offset 实现）。
struct TimeMarkerTriangle: View {
    let resetsAt: Date
    let windowDuration: TimeInterval
    let color: Color
    let trackWidth: CGFloat

    private func fraction(at now: Date) -> Double {
        guard now < resetsAt else { return 1 }
        let start = resetsAt.addingTimeInterval(-windowDuration)
        let f = now.timeIntervalSince(start) / windowDuration
        return min(max(f, 0), 1)
    }

    var body: some View {
        // 每分钟推进一次
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let fraction = fraction(at: context.date)
            let x = trackWidth * fraction
            Path { p in
                // 向下的等腰小三角形，底边 6pt，高 5pt，尖端朝上贴进度条底部
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x - 3, y: 5))
                p.addLine(to: CGPoint(x: x + 3, y: 5))
                p.closeSubpath()
            }
            .fill(color)
        }
        .frame(height: 5)
    }
}

// MARK: - 源余额区块

/// 余额型源（DeepSeek）的菜单区块：标题 + 今日用量/余额单行摘要
struct SourceBalanceSection: View {
    let source: any MonitoredSource
    let snapshot: BalanceSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 源头部：Logo + 名称（与配额区块样式统一；尺寸与设置面板一致）
            HStack(spacing: 8) {
                // Logo
                if let logoName = source.logoImageName {
                    Image(logoName)
                        .resizable()
                        .frame(width: 20, height: 20)
                }

                // 名称
                Text(snapshot.title)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                // 状态（如有）
                if let status = snapshot.status {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(status.color)
                            .frame(width: 6, height: 6)
                        Text(status.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // 单行摘要：今日用量（起始时间 + 金额）在左，余额在右。
            if let usageText = snapshot.todayUsageText {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text("今日用量")
                            .font(.caption)
                            .foregroundStyle(MenuPalette.secondary)

                        if let detail = snapshot.todayUsageDetail {
                            Text(detail)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(MenuPalette.tertiary)
                        }

                        Text(usageText)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(MenuPalette.primary)
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 8)

                    HStack(spacing: 4) {
                        Text("余额")
                            .font(.caption)
                            .foregroundStyle(MenuPalette.secondary)

                        Text(snapshot.currencySymbol + snapshot.total)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(MenuPalette.primary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .frame(maxWidth: .infinity)
            } else {
                // 无今日用量采样数据时，仅保留余额摘要。
                HStack(spacing: 8) {
                    Spacer(minLength: 0)

                    HStack(spacing: 4) {
                        Text("余额")
                            .font(.caption)
                            .foregroundStyle(MenuPalette.secondary)

                        Text(snapshot.currencySymbol + snapshot.total)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(MenuPalette.primary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .menuCard()
        .menuSurface()
    }
}

// MARK: - 源占位区块

/// 源无数据时的占位展示（如 DeepSeek 未配置 Key）
struct SourcePlaceholderSection: View {
    let source: any MonitoredSource

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: source.logoImageName != nil ? "exclamationmark.circle" : "questionmark.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(MenuPalette.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MenuPalette.primary)

                if source.isRefreshing {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.small)
                        Text("刷新中")
                            .font(.caption)
                            .foregroundStyle(MenuPalette.secondary)
                    }
                } else if let err = source.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(UsagePalette.high)
                        .lineLimit(2)
                } else {
                    Text("未配置 API Key · 前往设置添加")
                        .font(.caption)
                        .foregroundStyle(MenuPalette.secondary)
                }
            }

            Spacer(minLength: 0)
        }
        .menuCard()
        .menuSurface()
    }
}
