import AppKit
import PACore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private static let statusItemName = "PersonalAgent-status"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Accessory: resident in the menu bar, never in the Dock.
        NSApp.setActivationPolicy(.accessory)
        makeStatusItem()
        installEditingMenu()

        ChatPanelController.shared.setUp()
        Task {
            await AgentDirectory.shared.load()
            await ChatStore.shared.bootstrap(agent: AgentDirectory.shared.current)
        }
        // Show the panel right away: a menu bar item alone is easy to miss.
        ChatPanelController.shared.show()

        // Dev aid: defaults write com.sam.personal-agent dev.openTraceOnLaunch -bool YES
        if UserDefaults.standard.bool(forKey: "dev.openTraceOnLaunch") {
            TraceWindowController.shared.show()
        }
    }

    // MARK: Editing shortcuts

    /// 标准编辑快捷键（⌘C/⌘V/⌘X/⌘A/⌘Z）由 NSApp.mainMenu 的 key equivalent 分发到响应链。
    /// 这是个只用状态栏的 accessory 应用，从不显示菜单栏，之前也就没装主菜单，结果输入框里
    /// 连复制粘贴都不响应。accessory 应用激活时不画菜单栏，装一个只含「编辑」的主菜单即可，
    /// 快捷键生效而界面上看不到任何变化。
    private func installEditingMenu() {
        let items: [(title: String, action: String, key: String)] = [
            ("撤销", "undo:", "z"),
            ("重做", "redo:", "Z"),
            ("剪切", "cut:", "x"),
            ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"),
            ("全选", "selectAll:", "a"),
        ]
        let editMenu = NSMenu(title: "编辑")
        for (index, item) in items.enumerated() {
            if index == 2 { editMenu.addItem(.separator()) }
            editMenu.addItem(withTitle: item.title, action: Selector((item.action)), keyEquivalent: item.key)
        }

        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        edit.submenu = editMenu
        let main = NSMenu()
        main.addItem(edit)
        NSApp.mainMenu = main
    }

    // MARK: Menu bar item

    private func makeStatusItem() {
        // On notched Macs macOS parks a brand-new item right at the notch edge, where it is
        // never composited (the window reports visible, but nothing is drawn). Seeding the
        // saved position — the same preference ⌘-dragging writes — puts it in the visible
        // stretch right of the notch. A user drag overwrites this value afterwards.
        let positionKey = "NSStatusItem Preferred Position \(Self.statusItemName)"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(300, forKey: positionKey)
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = Self.statusItemName
        if let button = item.button {
            let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "个人助理")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "个人助理 · ⌥Space"
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        menu.delegate = self
        buildMenu()
        statusItem = item

    }

    /// Left click opens the chat, right (or control) click drops down the menu.
    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isSecondary = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true

        guard isSecondary else {
            ChatPanelController.shared.toggle()
            return
        }

        // Attaching the menu for one click is the documented way to have both behaviours.
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    private func buildMenu() {
        menu.removeAllItems()

        let open = NSMenuItem(title: "打开对话面板", action: #selector(openPanel), keyEquivalent: "")
        open.target = self
        open.toolTip = "⌥Space"
        open.attributedTitle = Self.titled("打开对话面板", suffix: "⌥Space")
        menu.addItem(open)

        let newChat = NSMenuItem(title: "新对话", action: #selector(newChat), keyEquivalent: "")
        newChat.target = self
        menu.addItem(newChat)

        menu.addItem(.separator())

        let sidebar = NSMenuItem(title: "显示/隐藏对话列表", action: #selector(toggleSidebar), keyEquivalent: "")
        sidebar.target = self
        sidebar.state = ChatStore.shared.showSidebar ? .on : .off
        menu.addItem(sidebar)

        let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    /// Grey shortcut hint on the right, like the system menus.
    private static func titled(_ title: String, suffix: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: title)
        result.append(NSAttributedString(
            string: "\t" + suffix,
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        ))
        return result
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        buildMenu()
    }

    // MARK: Actions

    @objc private func openPanel() {
        ChatPanelController.shared.show()
    }

    @objc private func newChat() {
        ChatStore.shared.newSession(agent: AgentDirectory.shared.current)
        ChatPanelController.shared.show()
    }

    @objc private func toggleSidebar() {
        ChatStore.shared.showSidebar.toggle()
        ChatPanelController.shared.show()
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
