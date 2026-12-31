import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import OSLog

private struct LegacyPSN {
    var highLongOfPSN: UInt32 = 0
    var lowLongOfPSN: UInt32 = 0
}

@_silgen_name("GetProcessForPID")
private func LegacyGetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<LegacyPSN>) -> OSStatus

@_silgen_name("SetFrontProcessWithOptions")
private func LegacySetFrontProcessWithOptions(_ psn: UnsafePointer<LegacyPSN>, _ options: UInt32) -> OSStatus

@_silgen_name("_AXUIElementGetWindow")
private func AXGetWindowID(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

enum ChatClient: String, CaseIterable {
    case current = "com.openai.codex"
    case classic = "com.openai.chat"

    var installedURL: URL? {
        let workspace = NSWorkspace.shared
        if let registered = workspace.urlForApplication(withBundleIdentifier: rawValue),
           Bundle(url: registered)?.bundleIdentifier == rawValue { return registered }
        let locations = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        for directory in locations {
            for name in ["ChatGPT.app", "ChatGPT Classic.app", "Codex.app"] {
                let candidate = directory.appendingPathComponent(name)
                if Bundle(url: candidate)?.bundleIdentifier == rawValue { return candidate }
            }
        }
        return nil
    }

}

struct PinnedChat {
    private static let pidKey = "pinnedChatPID"
    private static let launchKey = "pinnedChatLaunch"
    private static let hasProfileKey = "pinnedChatHasProfile"
    private static let profileKey = "pinnedChatProfile"
    private static let bundleKey = "pinnedChatBundleID"

    static func normalizeProfile(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    static func profileDisplayName(_ profile: String) -> String {
        let norm = normalizeProfile(profile)
        guard !norm.isEmpty else { return "默认主配置" }
        let name = URL(fileURLWithPath: norm).lastPathComponent
        return name.isEmpty ? norm : name
    }

    static func processUserDataDir(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return nil }
        let capacity = size + 1024
        var buffer = [UInt8](repeating: 0, count: capacity)
        var actualSize = capacity
        guard sysctl(&mib, UInt32(mib.count), &buffer, &actualSize, nil, 0) == 0,
              actualSize > MemoryLayout<Int32>.size else { return nil }

        var argc: Int32 = 0
        withUnsafeMutableBytes(of: &argc) { dst in
            buffer.withUnsafeBytes { src in
                dst.copyBytes(from: src.prefix(MemoryLayout<Int32>.size))
            }
        }
        guard argc >= 0, argc < 4096 else { return nil }

        var index = MemoryLayout<Int32>.size
        while index < actualSize, buffer[index] != 0 { index += 1 }
        while index < actualSize, buffer[index] == 0 { index += 1 }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        while args.count < Int(argc), index < actualSize {
            let start = index
            while index < actualSize, buffer[index] != 0 { index += 1 }
            if let arg = String(bytes: buffer[start..<index], encoding: .utf8) {
                args.append(arg)
            }
            while index < actualSize, buffer[index] == 0 { index += 1 }
        }

        let flag = "--user-data-dir"
        let prefix = flag + "="
        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg.hasPrefix(prefix) {
                return normalizeProfile(String(arg.dropFirst(prefix.count)))
            }
            if arg == flag, i + 1 < args.count {
                return normalizeProfile(args[i + 1])
            }
            i += 1
        }
        return ""
    }

    static func profileLabel(for pid: pid_t) -> String {
        guard let dir = processUserDataDir(pid: pid) else { return "未知配置" }
        return profileDisplayName(dir)
    }

    static func runningChatApplications() -> [NSRunningApplication] {
        var seen: Set<pid_t> = []
        var apps: [NSRunningApplication] = []
        for client in ChatClient.allCases {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: client.rawValue) {
                guard !app.isTerminated, app.activationPolicy != .prohibited else { continue }
                if seen.insert(app.processIdentifier).inserted {
                    apps.append(app)
                }
            }
        }
        return apps
    }

    static func resolve() -> (app: NSRunningApplication?, missingProfileName: String?) {
        let preferences = UserDefaults.standard
        let pid = pid_t(preferences.integer(forKey: pidKey))
        let savedLaunch = preferences.double(forKey: launchKey)
        let hasProfile = preferences.bool(forKey: hasProfileKey)
        let savedProfile = normalizeProfile(preferences.string(forKey: profileKey) ?? "")
        let savedBundle = preferences.string(forKey: bundleKey)

        // 1. Fast path: exact PID + launchDate still alive.
        if pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
           let identifier = app.bundleIdentifier, ChatClient(rawValue: identifier) != nil,
           let launched = app.launchDate, launched.timeIntervalSince1970 == savedLaunch {
            if !hasProfile {
                save(app)
            }
            return (app, nil)
        }

        let running = runningChatApplications()

        // 2. Persistent profile match across restarts.
        if hasProfile {
            let matches = running.filter { app in
                guard let dir = processUserDataDir(pid: app.processIdentifier) else { return false }
                return normalizeProfile(dir) == savedProfile
            }
            let sorted = matches.sorted { lhs, rhs in
                let lhsBundle = lhs.bundleIdentifier == savedBundle
                let rhsBundle = rhs.bundleIdentifier == savedBundle
                if lhsBundle != rhsBundle { return lhsBundle }
                let lhsDate = lhs.launchDate ?? .distantPast
                let rhsDate = rhs.launchDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.processIdentifier > rhs.processIdentifier
            }
            if let matched = sorted.first {
                save(matched)
                return (matched, nil)
            }
            return (nil, profileDisplayName(savedProfile))
        }

        // 3. One-time migration from legacy PID-only binding (v0.6.0 and earlier).
        let customProfileApps = running.compactMap { app -> (app: NSRunningApplication, dir: String)? in
            guard let dir = processUserDataDir(pid: app.processIdentifier), !dir.isEmpty else { return nil }
            return (app, dir)
        }
        if let migrated = customProfileApps.sorted(by: { lhs, rhs in
            let lhsDate = lhs.app.launchDate ?? .distantPast
            let rhsDate = rhs.app.launchDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.app.processIdentifier > rhs.app.processIdentifier
        }).first {
            save(migrated.app)
            return (migrated.app, nil)
        }

        if running.count >= 2 {
            let sorted = running.sorted { lhs, rhs in
                let lhsDate = lhs.launchDate ?? .distantPast
                let rhsDate = rhs.launchDate ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.processIdentifier > rhs.processIdentifier
            }
            if sorted[0].launchDate != sorted[1].launchDate {
                save(sorted[0])
                return (sorted[0], nil)
            }
        } else if running.count == 1, pid == 0 {
            save(running[0])
            return (running[0], nil)
        }

        return (nil, nil)
    }

    static var application: NSRunningApplication? { resolve().app }

    static func save(_ app: NSRunningApplication) {
        guard let launched = app.launchDate else { return }
        let preferences = UserDefaults.standard
        preferences.set(Int(app.processIdentifier), forKey: pidKey)
        preferences.set(launched.timeIntervalSince1970, forKey: launchKey)
        if let bundleID = app.bundleIdentifier {
            preferences.set(bundleID, forKey: bundleKey)
        }
        if let dir = processUserDataDir(pid: app.processIdentifier) {
            preferences.set(true, forKey: hasProfileKey)
            preferences.set(normalizeProfile(dir), forKey: profileKey)
        } else {
            preferences.set(false, forKey: hasProfileKey)
            preferences.removeObject(forKey: profileKey)
        }
    }
}

enum LoginAutoStart {
    static let label = "local.selectiongpt.mac"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) throws {
        let fm = FileManager.default
        let url = plistURL
        if enabled {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", "-g", "-a", Bundle.main.bundlePath, "--args", "--background"],
                "RunAtLoad": true,
                "LimitLoadToSessionType": "Aqua"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: url, options: .atomic)
        } else if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }
}

enum DualChatLauncher {
    static func appURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Applications/ChatGPT 双开.app"),
            URL(fileURLWithPath: "/Applications/ChatGPT 双开.app")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    @discardableResult
    static func launch() -> Bool {
        guard let url = appURL() else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config)
        return true
    }
}

struct StatusSnapshot {
    let enabled: Bool
    let trusted: Bool
    let targetSummary: String
    let targetOffline: Bool
    let newWindowReady: Bool
    let autoStartEnabled: Bool
    let hasDualChatLauncher: Bool
}

final class ControlWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let runStateValue = NSTextField(labelWithString: "")
    private let permissionValue = NSTextField(labelWithString: "")
    private let targetValue = NSTextField(wrappingLabelWithString: "")
    private let toggleButton = NSButton(title: "暂停自动划词", target: nil, action: nil)
    private let dualChatButton = NSButton(title: "启动双开 ChatGPT", target: nil, action: nil)
    private let autoStartCheckbox = NSButton(checkboxWithTitle: "开机自动启动（后台运行于菜单栏）", target: nil, action: nil)
    private var didCenter = false

    var onToggle: (() -> Void)?
    var onBind: (() -> Void)?
    var onOpenAccessibility: (() -> Void)?
    var onLaunchDualChat: (() -> Void)?
    var onResetSessions: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onToggleAutoStart: ((Bool) -> Void)?
    var onRelaunch: (() -> Void)?
    var onQuit: (() -> Void)?
    var onCloseToMenuBar: (() -> Void)?

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 356),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SelectionGPT 0.7.1"
        window.isReleasedWhenClosed = false
        super.init()
        window.delegate = self
        buildUI()
    }

    private func makeRow(label: String, valueView: NSTextField) -> NSStackView {
        let key = NSTextField(labelWithString: label)
        key.font = .systemFont(ofSize: 12.5, weight: .medium)
        key.textColor = .secondaryLabelColor
        key.alignment = .right
        key.setContentHuggingPriority(.required, for: .horizontal)
        key.widthAnchor.constraint(equalToConstant: 92).isActive = true

        valueView.font = .systemFont(ofSize: 12.5)
        valueView.lineBreakMode = .byWordWrapping
        valueView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [key, valueView])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        return row
    }

    private func makeButton(_ title: String, action: Selector, prominent: Bool = false) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        if prominent {
            btn.bezelColor = .controlAccentColor
        }
        return btn
    }

    private func buildUI() {
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = content

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 44).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 44).isActive = true

        let titleLabel = NSTextField(labelWithString: "SelectionGPT 划词助手")
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)

        let subtitleLabel = NSTextField(wrappingLabelWithString: "关闭此窗口将隐藏到菜单栏继续运行；点击「退出 SelectionGPT」或按 ⌘Q 彻底退出。")
        subtitleLabel.font = .systemFont(ofSize: 11.5)
        subtitleLabel.textColor = .secondaryLabelColor

        let textHeader = NSStackView(views: [titleLabel, subtitleLabel])
        textHeader.orientation = .vertical
        textHeader.alignment = .leading
        textHeader.spacing = 3

        let headerStack = NSStackView(views: [iconView, textHeader])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 12

        let statusBox = NSBox()
        statusBox.boxType = .primary
        statusBox.titlePosition = .noTitle
        statusBox.contentViewMargins = NSSize(width: 12, height: 10)
        let statusStack = NSStackView(views: [
            makeRow(label: "运行状态：", valueView: runStateValue),
            makeRow(label: "辅助功能权限：", valueView: permissionValue),
            makeRow(label: "目标 ChatGPT：", valueView: targetValue)
        ])
        statusStack.orientation = .vertical
        statusStack.alignment = .leading
        statusStack.spacing = 8
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        if let boxContent = statusBox.contentView {
            boxContent.addSubview(statusStack)
            NSLayoutConstraint.activate([
                statusStack.topAnchor.constraint(equalTo: boxContent.topAnchor),
                statusStack.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor),
                statusStack.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor),
                statusStack.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor)
            ])
        }

        toggleButton.target = self
        toggleButton.action = #selector(handleToggle)
        toggleButton.bezelStyle = .rounded
        let bindButton = makeButton("绑定目标窗口…", action: #selector(handleBind))
        let axButton = makeButton("打开辅助功能设置", action: #selector(handleOpenAccessibility))
        let actionsRow1 = NSStackView(views: [toggleButton, bindButton, axButton])
        actionsRow1.orientation = .horizontal
        actionsRow1.distribution = .fillEqually
        actionsRow1.spacing = 8

        dualChatButton.target = self
        dualChatButton.action = #selector(handleLaunchDualChat)
        dualChatButton.bezelStyle = .rounded
        let resetButton = makeButton("重置窗口会话", action: #selector(handleResetSessions))
        let refreshButton = makeButton("刷新状态", action: #selector(handleRefresh))
        let actionsRow2 = NSStackView(views: [dualChatButton, resetButton, refreshButton])
        actionsRow2.orientation = .horizontal
        actionsRow2.distribution = .fillEqually
        actionsRow2.spacing = 8

        autoStartCheckbox.target = self
        autoStartCheckbox.action = #selector(handleAutoStart)
        autoStartCheckbox.font = .systemFont(ofSize: 12.5)

        let separator = NSBox()
        separator.boxType = .separator

        let relaunchButton = makeButton("重启", action: #selector(handleRelaunch))
        let hideButton = makeButton("隐藏到菜单栏", action: #selector(handleHide))
        let quitButton = makeButton("退出 SelectionGPT", action: #selector(handleQuit), prominent: true)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottomRow = NSStackView(views: [relaunchButton, spacer, hideButton, quitButton])
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 8

        let root = NSStackView(views: [
            headerStack,
            statusBox,
            actionsRow1,
            actionsRow2,
            autoStartCheckbox,
            separator,
            bottomRow
        ])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            headerStack.widthAnchor.constraint(equalTo: root.widthAnchor),
            statusBox.widthAnchor.constraint(equalTo: root.widthAnchor),
            actionsRow1.widthAnchor.constraint(equalTo: root.widthAnchor),
            actionsRow2.widthAnchor.constraint(equalTo: root.widthAnchor),
            separator.widthAnchor.constraint(equalTo: root.widthAnchor),
            bottomRow.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
    }

    func update(snapshot: StatusSnapshot) {
        if snapshot.enabled {
            runStateValue.stringValue = "已启用自动划词（手动 Ctrl+Option+G）"
            runStateValue.textColor = .systemGreen
            toggleButton.title = "暂停自动划词"
        } else {
            runStateValue.stringValue = "已暂停"
            runStateValue.textColor = .secondaryLabelColor
            toggleButton.title = "启用自动划词"
        }

        if snapshot.trusted {
            permissionValue.stringValue = "已授权 ✓"
            permissionValue.textColor = .systemGreen
        } else {
            permissionValue.stringValue = "未授权 ✕（请在系统设置中重新添加，将自动生效）"
            permissionValue.textColor = .systemOrange
        }

        if snapshot.targetOffline {
            targetValue.stringValue = snapshot.targetSummary
            targetValue.textColor = .systemOrange
        } else if snapshot.newWindowReady {
            targetValue.stringValue = snapshot.targetSummary + "\n新建窗口菜单已就绪 ✓"
            targetValue.textColor = .labelColor
        } else {
            targetValue.stringValue = snapshot.targetSummary
            targetValue.textColor = .secondaryLabelColor
        }

        dualChatButton.isEnabled = snapshot.hasDualChatLauncher
        dualChatButton.toolTip = snapshot.hasDualChatLauncher ? "启动 ChatGPT 双开.app" : "未找到 ChatGPT 双开.app"
        autoStartCheckbox.state = snapshot.autoStartEnabled ? .on : .off
    }

    func show(snapshot: StatusSnapshot) {
        update(snapshot: snapshot)
        if !didCenter {
            window.center()
            didCenter = true
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        onCloseToMenuBar?()
    }

    @objc private func handleToggle() { onToggle?() }
    @objc private func handleBind() { onBind?() }
    @objc private func handleOpenAccessibility() { onOpenAccessibility?() }
    @objc private func handleLaunchDualChat() { onLaunchDualChat?() }
    @objc private func handleResetSessions() { onResetSessions?() }
    @objc private func handleRefresh() { onRefresh?() }
    @objc private func handleAutoStart() { onToggleAutoStart?(autoStartCheckbox.state == .on) }
    @objc private func handleRelaunch() { onRelaunch?() }
    @objc private func handleHide() { window.performClose(nil) }
    @objc private func handleQuit() { onQuit?() }
}

enum Action: String, CaseIterable {
    case copy = "复制", search = "搜索", translate = "翻译", explain = "解释", ask = "问 ChatGPT"
    var symbol: String {
        switch self {
        case .copy: return "doc.on.doc"
        case .search: return "magnifyingglass"
        case .translate: return "character.bubble"
        case .explain: return "lightbulb"
        case .ask: return "bubble.left.and.bubble.right"
        }
    }
    func prompt(_ text: String, question: String = "") -> String {
        switch self {
        case .copy: return text
        case .search: return "请联网搜索以下内容，直接给出关键结论和可靠来源链接。\n\n" + text
        case .translate: return "将以下文本翻译成中文；如果原文主要是中文，则翻译成英文。保留专业术语、公式和代码，只输出译文。\n\n" + text
        case .explain: return "用中文简洁解释以下内容，先给直观含义，再给必要的例子；如果是代码，说明输入、输出和作用。\n\n" + text
        case .ask: return "参考以下选中内容：\n\n" + text + "\n\n我的问题：" + question
        }
    }
}

final class SelectionButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
final class AskPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AskTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var placeholder: String = "输入你的问题…（回车换行，⌘↩ 发送）"

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty, !hasMarkedText() {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let inset = textContainerInset
            let pad = textContainer?.lineFragmentPadding ?? 5
            let pt = NSPoint(x: inset.width + pad, y: inset.height)
            (placeholder as NSString).draw(at: pt, withAttributes: attrs)
        }
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, event.keyCode == 36 || event.keyCode == 76 {
            if hasMarkedText() { unmarkText() }
            onSubmit?()
            return
        }
        super.keyDown(with: event)
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, event.keyCode == 36 || event.keyCode == 76 {
            if hasMarkedText() { unmarkText() }
            onSubmit?()
            return true
        }
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "v": paste(nil); return true
            case "c": copy(nil); return true
            case "x": cut(nil); return true
            case "a": selectAll(nil); return true
            case "z": undoManager?.undo(); return true
            default: break
            }
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            undoManager?.redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return
        }
        super.doCommand(by: selector)
    }
}

final class AskDialogController: NSObject, NSWindowDelegate {
    let panel: AskPanel
    let textView: AskTextView
    private var completed = false
    private let completion: (String?) -> Void

    init(context: String, anchorPoint: NSPoint, completion: @escaping (String?) -> Void) {
        self.completion = completion
        let panelWidth: CGFloat = 420
        let panelHeight: CGFloat = 236
        panel = AskPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "问 ChatGPT"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let scrollFrame = NSRect(x: 16, y: 52, width: panelWidth - 32, height: 122)
        let scrollView = NSScrollView(frame: scrollFrame)
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        let contentSize = scrollView.contentSize
        textView = AskTextView(frame: NSRect(origin: .zero, size: contentSize))
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: contentSize.width, height: .greatestFiniteMagnitude)
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 6, height: 8)
        scrollView.documentView = textView

        super.init()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        panel.contentView = content

        let hint = NSTextField(labelWithString: "针对选中内容提问（回车换行，⌘↩ 发送，Esc 取消）")
        hint.frame = NSRect(x: 16, y: 204, width: panelWidth - 32, height: 18)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        content.addSubview(hint)

        let singleLinePreview = context
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = NSTextField(labelWithString: "已选：" + singleLinePreview)
        preview.frame = NSRect(x: 16, y: 182, width: panelWidth - 32, height: 16)
        preview.font = .systemFont(ofSize: 11.5)
        preview.textColor = .tertiaryLabelColor
        preview.lineBreakMode = .byTruncatingTail
        content.addSubview(preview)

        content.addSubview(scrollView)

        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancelClicked))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: panelWidth - 196, y: 14, width: 72, height: 28)
        content.addSubview(cancelButton)

        let sendButton = NSButton(title: "发送 (⌘↩)", target: self, action: #selector(submitClicked))
        sendButton.bezelStyle = .rounded
        sendButton.bezelColor = .controlAccentColor
        sendButton.keyEquivalent = ""
        sendButton.frame = NSRect(x: panelWidth - 116, y: 14, width: 100, height: 28)
        content.addSubview(sendButton)

        textView.onSubmit = { [weak self] in self?.submitClicked() }
        textView.onCancel = { [weak self] in self?.cancel() }

        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchorPoint) }) ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let winSize = panel.frame.size
            let rawX = visible.midX - winSize.width / 2
            let rawY = visible.midY - winSize.height / 2 + visible.height * 0.06
            let x = min(max(rawX, visible.minX + 12), visible.maxX - winSize.width - 12)
            let y = min(max(rawY, visible.minY + 12), visible.maxY - winSize.height - 12)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    func show(activateApp: @escaping () -> Void) {
        panel.delegate = self
        panel.initialFirstResponder = textView
        panel.makeKeyAndOrderFront(nil)
        activateApp()
        panel.makeKey()
        _ = panel.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.updateInsertionPointStateAndRestartTimer(true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.completed else { return }
            if !self.panel.isKeyWindow || self.panel.firstResponder !== self.textView {
                activateApp()
                self.panel.makeKeyAndOrderFront(nil)
                _ = self.panel.makeFirstResponder(self.textView)
                self.textView.updateInsertionPointStateAndRestartTimer(true)
            }
        }
    }

    @objc private func submitClicked() {
        finish(with: textView.string)
    }

    @objc private func cancelClicked() {
        cancel()
    }

    func cancel() {
        finish(with: nil)
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: nil)
    }

    private func finish(with result: String?) {
        guard !completed else { return }
        completed = true
        panel.delegate = nil
        panel.orderOut(nil)
        completion(result)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private struct Composer {
        let editor: AXUIElement
        let window: AXUIElement
    }

    private struct SessionBinding {
        let targetPID: pid_t
        var chatWindowID: CGWindowID
        var conversationID: String?
        var conversationTitle: String?
    }

    private var bar: FloatingPanel!
    private var status: NSStatusItem!
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var pending: DispatchWorkItem?
    private var selected = ""
    private var selectedSourceWindowID: CGWindowID = 0
    private var lastSelectionPoint: NSPoint = .zero
    private var activeAskDialog: AskDialogController?
    private var windowSessions: [CGWindowID: SessionBinding] = [:]
    private var down: NSPoint?
    private var enabled = true
    private var revision = 0
    private var busy = false
    private let log = Logger(subsystem: "local.selectiongpt.mac", category: "Handoff")
    private let eventMarker: Int64 = 0x53475054
    private var boundApplication: NSRunningApplication?
    private var mouseBindingDeadline: Date?
    private var accessibilityEnabledAt: [pid_t: Date] = [:]
    private weak var toggleMenuItem: NSMenuItem?
    private var controlWindow: ControlWindowController?
    private var healthTimer: Timer?
    private var lastKnownTrusted = false
    private let launchedInBackground = CommandLine.arguments.contains("--background")
    private var workspaceObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let myBundleID = Bundle.main.bundleIdentifier {
            let myPID = ProcessInfo.processInfo.processIdentifier
            if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: myBundleID)
                .first(where: { $0.processIdentifier != myPID && !$0.isTerminated }) {
                existing.activate(options: [.activateIgnoringOtherApps])
                NSApp.terminate(nil)
                return
            }
        }
        installMainMenu()
        NSApp.setActivationPolicy(.accessory)
        _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.4)
        createBar()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "text.cursor", accessibilityDescription: "SelectionGPT")
        let menu = NSMenu()
        menu.addItem(withTitle: "打开控制面板…", action: #selector(showControlPanel), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let toggleItem = NSMenuItem(title: "启用 / 暂停自动划词", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = .on
        menu.addItem(toggleItem)
        toggleMenuItem = toggleItem
        menu.addItem(withTitle: "用鼠标绑定目标 ChatGPT 实例…", action: #selector(armMouseBinding), keyEquivalent: "").target = self
        menu.addItem(withTitle: "检查 ChatGPT 连接", action: #selector(checkConnection), keyEquivalent: "").target = self
        menu.addItem(withTitle: "重置各窗口的会话复用记录", action: #selector(resetWindowSessions), keyEquivalent: "").target = self
        menu.addItem(withTitle: "辅助功能权限", action: #selector(openAccessibilitySettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "使用方式：拖选或双击；手动 Ctrl+Option+G", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "重启 SelectionGPT", action: #selector(relaunchSelf), keyEquivalent: "").target = self
        menu.addItem(withTitle: "退出 SelectionGPT", action: #selector(quit), keyEquivalent: "q").target = self
        status.menu = menu

        let trusted = AXIsProcessTrusted()
        lastKnownTrusted = trusted
        if !trusted { permissions() }
        let targetStatus = resolvedTargetStatus()
        let targetApp = targetStatus.app
        let targetPID = targetApp?.processIdentifier ?? 0
        let profileText: String
        if targetPID > 0 {
            profileText = PinnedChat.profileLabel(for: targetPID)
        } else if let missing = targetStatus.missingProfileName {
            profileText = "offline:\(missing)"
        } else {
            profileText = "unbound"
        }
        var newWindowMenuAvailable = false
        if trusted, targetPID > 0 {
            let appAX = AXUIElementCreateApplication(targetPID)
            AXUIElementSetMessagingTimeout(appAX, 0.5)
            newWindowMenuAvailable = findNewWindowMenuItem(in: appAX) != nil
        }
        log.notice("Startup status: version=0.7.1, trusted=\(trusted, privacy: .public), pinnedPID=\(targetPID, privacy: .public), profile=\(profileText, privacy: .public), newWindowMenuAvailable=\(newWindowMenuAvailable, privacy: .public), background=\(self.launchedInBackground, privacy: .public)")

        installEventMonitors()
        startHealthMonitoring()
        updateMenuBarTooltip(trusted: trusted, targetStatus: targetStatus)
        if !launchedInBackground || !trusted {
            showControlPanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        healthTimer?.invalidate()
        healthTimer = nil
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "隐藏到菜单栏", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 SelectionGPT", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func installEventMonitors() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown,.leftMouseUp,.keyDown,.keyUp,.scrollWheel,.rightMouseDown]) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { self?.hide() }
            return event
        }
    }

    private func startHealthMonitoring() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshHealthAndUI(periodic: true)
        }
        let center = NSWorkspace.shared.notificationCenter
        let wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                if AXIsProcessTrusted() {
                    self.installEventMonitors()
                    self.log.notice("Reinstalled event monitors after system wake")
                }
                self.refreshHealthAndUI(periodic: false)
            }
        }
        let launchObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bid = app.bundleIdentifier, ChatClient(rawValue: bid) != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                self.boundApplication = nil
                _ = self.resolvedTargetStatus()
                self.refreshHealthAndUI(periodic: false)
            }
        }
        let termObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bid = app.bundleIdentifier, ChatClient(rawValue: bid) != nil else { return }
            if self.boundApplication?.processIdentifier == app.processIdentifier {
                self.boundApplication = nil
            }
            self.accessibilityEnabledAt.removeValue(forKey: app.processIdentifier)
            self.refreshHealthAndUI(periodic: false)
        }
        workspaceObservers = [wakeObserver, launchObserver, termObserver]
    }

    private func buildStatusSnapshot(trusted: Bool, targetStatus: (app: NSRunningApplication?, missingProfileName: String?)) -> StatusSnapshot {
        var targetSummary = "尚未绑定目标 ChatGPT 实例"
        var targetOffline = false
        var newWindowReady = false
        if let app = targetStatus.app {
            let pid = app.processIdentifier
            let profile = PinnedChat.profileLabel(for: pid)
            targetSummary = "已绑定：\(profile)（PID \(pid)）"
            if trusted {
                let appAX = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appAX, 0.35)
                newWindowReady = findNewWindowMenuItem(in: appAX) != nil
            }
        } else if let missing = targetStatus.missingProfileName {
            targetOffline = true
            targetSummary = "已绑定配置「\(missing)」（当前未运行）"
        }
        return StatusSnapshot(
            enabled: enabled,
            trusted: trusted,
            targetSummary: targetSummary,
            targetOffline: targetOffline,
            newWindowReady: newWindowReady,
            autoStartEnabled: LoginAutoStart.isEnabled,
            hasDualChatLauncher: DualChatLauncher.appURL() != nil
        )
    }

    private func updateMenuBarTooltip(trusted: Bool, targetStatus: (app: NSRunningApplication?, missingProfileName: String?)) {
        if !trusted {
            status.button?.toolTip = "SelectionGPT：未授权辅助功能，请打开控制面板设置"
        } else if !enabled {
            status.button?.toolTip = "SelectionGPT：已暂停自动划词"
        } else if let app = targetStatus.app {
            status.button?.toolTip = "SelectionGPT：运行中（目标 \(PinnedChat.profileLabel(for: app.processIdentifier))）"
        } else if let missing = targetStatus.missingProfileName {
            status.button?.toolTip = "SelectionGPT：等待双开实例「\(missing)」启动"
        } else {
            status.button?.toolTip = "SelectionGPT：运行中（尚未绑定目标窗口）"
        }
    }

    private func refreshHealthAndUI(periodic: Bool) {
        let trusted = AXIsProcessTrusted()
        if trusted && !lastKnownTrusted {
            lastKnownTrusted = true
            installEventMonitors()
            log.notice("Accessibility permission became trusted; reinstalled global event monitors")
        } else if !trusted && lastKnownTrusted {
            lastKnownTrusted = false
            log.notice("Accessibility permission lost")
        }
        let shouldUpdateUI = !periodic || !trusted || (controlWindow?.window.isVisible == true)
        guard shouldUpdateUI else { return }
        let targetStatus = resolvedTargetStatus()
        updateMenuBarTooltip(trusted: trusted, targetStatus: targetStatus)
        if let cw = controlWindow, cw.window.isVisible {
            cw.update(snapshot: buildStatusSnapshot(trusted: trusted, targetStatus: targetStatus))
        }
    }

    @objc private func showControlPanel() {
        if controlWindow == nil {
            let cw = ControlWindowController()
            cw.onToggle = { [weak self] in
                self?.toggle()
                self?.refreshHealthAndUI(periodic: false)
            }
            cw.onBind = { [weak self] in self?.armMouseBinding() }
            cw.onOpenAccessibility = { [weak self] in self?.openAccessibilitySettings() }
            cw.onLaunchDualChat = { [weak self] in
                guard let self else { return }
                if !DualChatLauncher.launch() {
                    self.fail("未找到 ChatGPT 双开.app，请确认其位置。")
                }
            }
            cw.onResetSessions = { [weak self] in self?.resetWindowSessions() }
            cw.onRefresh = { [weak self] in self?.refreshHealthAndUI(periodic: false) }
            cw.onToggleAutoStart = { [weak self] wantEnabled in
                guard let self else { return }
                do {
                    try LoginAutoStart.setEnabled(wantEnabled)
                    self.log.notice("Updated login auto-start: \(wantEnabled, privacy: .public)")
                } catch {
                    self.fail("无法更新开机自启设置：\(error.localizedDescription)")
                }
                self.refreshHealthAndUI(periodic: false)
            }
            cw.onRelaunch = { [weak self] in self?.relaunchSelf() }
            cw.onQuit = { [weak self] in self?.quit() }
            cw.onCloseToMenuBar = {
                NSApp.setActivationPolicy(.accessory)
            }
            controlWindow = cw
        }
        NSApp.setActivationPolicy(.regular)
        let snapshot = buildStatusSnapshot(trusted: AXIsProcessTrusted(), targetStatus: resolvedTargetStatus())
        NSApp.activate(ignoringOtherApps: true)
        controlWindow?.show(snapshot: snapshot)
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        permissions()
    }

    @objc private func relaunchSelf() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        var args = ["--wait-pid=\(ProcessInfo.processInfo.processIdentifier)"]
        if controlWindow?.window.isVisible != true {
            args.append("--background")
        }
        config.arguments = args
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    @objc private func permissions() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }
    @objc private func toggle() {
        enabled.toggle()
        toggleMenuItem?.state = enabled ? .on : .off
        if !enabled {
            hide()
            activeAskDialog?.cancel()
        }
        refreshHealthAndUI(periodic: false)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !enabled {
            enabled = true
            toggleMenuItem?.state = .on
        }
        showControlPanel()
        return false
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func resetWindowSessions() {
        guard !busy else { return }
        windowSessions.removeAll()
        status.button?.toolTip = "已清空窗口会话复用记录"
        log.notice("Cleared all per-source-window ChatGPT session mappings")
        fail("已清空各窗口与 ChatGPT 会话的绑定记录；下次划词将重新新建窗口。")
    }

    @objc private func armMouseBinding() {
        guard !busy else { return }
        guard AXIsProcessTrusted() else { permissions(); return }
        let alert = NSAlert()
        alert.messageText = "绑定目标 ChatGPT 实例"
        alert.informativeText = "点「开始」后，在 25 秒内切换到目标 ChatGPT 窗口并点击任意位置（或按 Control+Option+B）。菜单栏出现 ✓ 表示绑定成功；不同来源窗口各自对应独立会话窗口，同一来源窗口复用并延续原有会话。"
        alert.addButton(withTitle: "开始")
        alert.addButton(withTitle: "取消")
        busy = true
        NSApp.activate(ignoringOtherApps: true)
        let result = alert.runModal()
        busy = false
        if result == .alertFirstButtonReturn {
            mouseBindingDeadline = Date().addingTimeInterval(25)
            status.button?.toolTip = "请点击目标 ChatGPT 窗口任意位置"
        }
    }
    @objc private func checkConnection() {
        guard !busy else { return }
        let trusted = AXIsProcessTrusted()
        let permission = trusted ? "辅助功能已授权" : "需要在系统设置中授权辅助功能"
        let target: String
        let targetStatus = resolvedTargetStatus()
        if let app = targetStatus.app {
            let pid = app.processIdentifier
            let profile = PinnedChat.profileLabel(for: pid)
            if trusted {
                let appAX = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appAX, 0.5)
                if findNewWindowMenuItem(in: appAX) != nil {
                    target = "已绑定目标 ChatGPT 实例（PID \(pid)，配置：\(profile)）\n新建窗口菜单已就绪"
                } else {
                    target = "已绑定目标 ChatGPT 实例（PID \(pid)，配置：\(profile)）\n暂未检测到「新建窗口」菜单项"
                }
            } else {
                target = "已绑定目标 ChatGPT 实例（PID \(pid)，配置：\(profile)）\n授权辅助功能后可检测新建窗口菜单"
            }
        } else if let missing = targetStatus.missingProfileName {
            target = "已绑定配置：\(missing)（当前未运行）\n启动该 ChatGPT 后将自动恢复绑定"
        } else {
            target = "尚未绑定目标 ChatGPT 实例"
        }
        fail(permission + "\n" + target)
    }

    private func createBar() {
        let size = NSSize(width: 470, height: 44)
        bar = FloatingPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        bar.isOpaque = false
        bar.backgroundColor = .clear
        bar.hasShadow = true
        bar.level = .floating
        bar.isFloatingPanel = true
        bar.hidesOnDeactivate = false
        bar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.distribution = .fillProportionally
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, action) in Action.allCases.enumerated() {
            let button = SelectionButton(title: action.rawValue, target: self, action: #selector(chosen(_:)))
            button.tag = index
            button.bezelStyle = .inline
            button.isBordered = false
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: action.rawValue)
            button.imagePosition = .imageLeading
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
            stack.addArrangedSubview(button)
        }
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor)
        ])
        bar.contentView = effect
    }
    private func hide() {
        pending?.cancel()
        revision += 1
        if bar.isVisible { bar.orderOut(nil) }
    }
    private func handle(_ event: NSEvent) {
        guard !busy else { return }
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == eventMarker { return }
        if event.type == .keyDown, event.keyCode == 11,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option] {
            if !event.isARepeat { bindFrontWindow() }
            return
        }
        guard enabled else { return }
        let point = NSEvent.mouseLocation
        if let deadline = mouseBindingDeadline {
            if Date() >= deadline {
                mouseBindingDeadline = nil
            } else if event.type == .leftMouseUp,
                      let identifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                      ChatClient(rawValue: identifier) != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    guard let self, self.mouseBindingDeadline == deadline, !self.busy else { return }
                    self.bindFrontWindow(reportFailure: false)
                }
                return
            }
        }
        switch event.type {
        case .leftMouseDown:
            if bar.isVisible && bar.frame.contains(point) { return }
            hide()
            down = point
        case .leftMouseUp:
            guard let start = down else { return }
            down = nil
            let distance = hypot(point.x-start.x, point.y-start.y)
            if distance >= 5 || event.clickCount >= 2 { schedule(point) }
        case .keyDown:
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 5 && flags == [.control, .option] {
                schedule(point)
            } else if event.keyCode == 53 || !flags.contains(.shift) {
                hide()
            }
        case .keyUp:
            if event.modifierFlags.contains(.shift) && [123,124,125,126].contains(event.keyCode) { schedule(point) }
        case .scrollWheel, .rightMouseDown: hide()
        default: break
        }
    }
    private func schedule(_ point: NSPoint) {
        pending?.cancel()
        revision += 1
        let current = revision
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, current == self.revision, AXIsProcessTrusted() else { return }
            self.capture(point, revision: current)
        }
        pending = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13, execute: task)
    }
    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
    private func axWindowID(of element: AXUIElement?) -> CGWindowID {
        guard let element else { return 0 }
        var wid: CGWindowID = 0
        return AXGetWindowID(element, &wid) == .success ? wid : 0
    }

    private func resolveSourceWindowID(focusedElement: AXUIElement?, at appKitPoint: NSPoint) -> CGWindowID {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var sourcePID: pid_t = 0
        if let focusedElement {
            var elementPID: pid_t = 0
            if AXUIElementGetPid(focusedElement, &elementPID) == .success,
               elementPID > 0, elementPID != ownPID {
                sourcePID = elementPID
            }
        }
        if sourcePID == 0, let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           frontPID > 0, frontPID != ownPID {
            sourcePID = frontPID
        }
        guard sourcePID > 0, sourcePID != ownPID else { return 0 }

        if let focusedElement {
            let directID = axWindowID(of: ref(attribute(focusedElement, kAXWindowAttribute)))
            if directID != 0 { return directID }
            let ancestorID = axWindowID(of: ancestorWindow(of: focusedElement))
            if ancestorID != 0 { return ancestorID }
        }
        let sourceAppAX = AXUIElementCreateApplication(sourcePID)
        AXUIElementSetMessagingTimeout(sourceAppAX, 0.25)
        let focusedWinID = axWindowID(of: ref(attribute(sourceAppAX, kAXFocusedWindowAttribute)))
        if focusedWinID != 0 { return focusedWinID }
        let mainWinID = axWindowID(of: ref(attribute(sourceAppAX, kAXMainWindowAttribute)))
        if mainWinID != 0 { return mainWinID }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return 0
        }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let cgPoint = CGPoint(x: appKitPoint.x, y: primaryH - appKitPoint.y)
        var firstCandidate: CGWindowID = 0
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? Int32) == sourcePID,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let num = info[kCGWindowNumber as String] as? UInt32,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 120, rect.height >= 80 else { continue }
            if rect.contains(cgPoint) { return num }
            if firstCandidate == 0 { firstCandidate = num }
        }
        return firstCandidate
    }

    private func capture(_ point: NSPoint, revision current: Int) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID { return }
        if IsSecureEventInputEnabled() { return }
        var element: AXUIElement? = ref(attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute))
        if element == nil,
           let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           frontPID > 0, frontPID != ownPID {
            let frontAX = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(frontAX, 0.25)
            element = ref(attribute(frontAX, kAXFocusedUIElementAttribute))
            let now = Date()
            if element == nil,
               accessibilityEnabledAt[frontPID].map({ now.timeIntervalSince($0) >= 3.0 }) ?? true {
                accessibilityEnabledAt[frontPID] = now
                enableRendererAccessibility(frontAX)
                element = ref(attribute(frontAX, kAXFocusedUIElementAttribute))
                    ?? ref(attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute))
            }
        }
        let sourceWinID: CGWindowID
        if let element {
            let subrole = attribute(element, kAXSubroleAttribute) as? String ?? ""
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            if subrole == "AXSecureTextField" || role == "AXSecureTextField" || subrole.lowercased().contains("secure") { return }
            sourceWinID = resolveSourceWindowID(focusedElement: element, at: point)
            if let text = attribute(element, kAXSelectedTextAttribute) as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                show(text, sourceWindowID: sourceWinID, at: point)
                return
            }
        } else {
            sourceWinID = resolveSourceWindowID(focusedElement: nil, at: point)
            log.info("Focused AX element unavailable; falling back to clipboard capture for sourceWindow=\(sourceWinID, privacy: .public)")
        }
        // Some browsers and editors do not expose AXSelectedText. Temporarily copy
        // the current selection and restore every clipboard item's available data.
        let pb = NSPasteboard.general
        let before = pb.changeCount
        let original = (pb.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let snapshot = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { snapshot.setData(data, forType: type) }
            }
            return snapshot
        }
        guard let src = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false) else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.setIntegerValueField(.eventSourceUserData, value: eventMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: eventMarker)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard pb.changeCount != before else { return }
            let changed = pb.changeCount
            let text = pb.string(forType: .string)
            if pb.changeCount == changed {
                pb.clearContents()
                if !original.isEmpty { _ = pb.writeObjects(original) }
            }
            guard let self = self, self.revision == current, let text = text else { return }
            self.show(text, sourceWindowID: sourceWinID, at: point)
        }
    }
    private func show(_ text: String, sourceWindowID: CGWindowID, at point: NSPoint) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        // Retain the exact selection for local copying.
        selected = text
        selectedSourceWindowID = sourceWindowID
        lastSelectionPoint = point
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let width = bar.frame.width
        let height = bar.frame.height
        let x = min(max(point.x - width/2, visible.minX + 6), visible.maxX - width - 6)
        let above = point.y + 14
        let y = above + height <= visible.maxY ? above : max(visible.minY + 6, point.y - height - 14)
        bar.setFrameOrigin(NSPoint(x: x, y: y))
        bar.orderFrontRegardless()
    }
    @objc private func chosen(_ sender: NSButton) {
        let action = Action.allCases[sender.tag]
        let context = selected
        let sourceWindowID = selectedSourceWindowID
        hide()
        if action == .copy {
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            clipboard.setString(context, forType: .string)
            return
        }
        if action == .ask {
            busy = true
            DispatchQueue.main.async { [weak self] in
                self?.presentAskDialogAndSend(context: context, sourceWindowID: sourceWindowID)
            }
            return
        }
        openChat(action, text: context, question: "", sourceWindowID: sourceWindowID)
    }

    private func forceActivateSelf() {
        var psn = LegacyPSN()
        if LegacyGetProcessForPID(ProcessInfo.processInfo.processIdentifier, &psn) == noErr {
            _ = LegacySetFrontProcessWithOptions(&psn, 1)
        }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        _ = NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
    }

    private func presentAskDialogAndSend(context: String, sourceWindowID: CGWindowID) {
        activeAskDialog?.cancel()
        let dialog = AskDialogController(context: context, anchorPoint: lastSelectionPoint) { [weak self] rawQuestion in
            guard let self else { return }
            self.activeAskDialog = nil
            guard let rawQuestion else {
                self.busy = false
                return
            }
            var question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
            if question.isEmpty { question = "请解释并分析这段内容。" }
            if #available(macOS 14.0, *), let target = self.resolvedTargetApplication() {
                NSApp.yieldActivation(to: target)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self else { return }
                self.busy = false
                self.openChat(.ask, text: context, question: question, sourceWindowID: sourceWindowID)
            }
        }
        activeAskDialog = dialog
        dialog.show { [weak self] in
            self?.forceActivateSelf()
        }
        log.notice("Opened AskPanel: isActive=\(NSApp.isActive, privacy: .public), isKey=\(dialog.panel.isKeyWindow, privacy: .public), firstResponderIsEditor=\(dialog.panel.firstResponder === dialog.textView, privacy: .public)")
    }

    private func resolvedTargetStatus() -> (app: NSRunningApplication?, missingProfileName: String?) {
        if let app = boundApplication, !app.isTerminated {
            return (app, nil)
        }
        boundApplication = nil
        let resolved = PinnedChat.resolve()
        if let app = resolved.app, !app.isTerminated {
            boundApplication = app
            return (app, nil)
        }
        return (nil, resolved.missingProfileName)
    }

    private func resolvedTargetApplication() -> NSRunningApplication? {
        resolvedTargetStatus().app
    }

    private func bindFrontWindow(reportFailure: Bool = true) {
        guard AXIsProcessTrusted() else { permissions(); return }
        hide()
        guard let app = NSWorkspace.shared.frontmostApplication,
              let identifier = app.bundleIdentifier,
              ChatClient(rawValue: identifier) != nil else {
            if reportFailure { fail("请先切换到目标 ChatGPT 窗口，再点击任意位置或按 Control+Option+B。") }
            return
        }
        let pid = app.processIdentifier
        boundApplication = app
        mouseBindingDeadline = nil
        PinnedChat.save(app)
        let profile = PinnedChat.profileLabel(for: pid)
        status.button?.toolTip = "已绑定目标 ChatGPT 实例（PID \(pid)，配置：\(profile)）"
        status.button?.title = " ✓"
        log.notice("Bound target ChatGPT instance pid \(pid, privacy: .public), profile=\(profile, privacy: .public)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.status.button?.title = ""
        }
    }

    @discardableResult
    private func activateFrontWindowOnly(of application: NSRunningApplication,
                                         allowFullActivateFallback: Bool = false) -> Bool {
        if #available(macOS 14.0, *), NSApp.isActive {
            NSApp.yieldActivation(to: application)
        }
        var psn = LegacyPSN()
        let pid = application.processIdentifier
        if LegacyGetProcessForPID(pid, &psn) == noErr,
           LegacySetFrontProcessWithOptions(&psn, 1) == noErr,
           !allowFullActivateFallback {
            return true
        }
        return application.activate(options: [.activateIgnoringOtherApps])
    }

    private func migrateSourceKey(from oldID: CGWindowID, to newID: CGWindowID) {
        guard oldID != 0, newID != 0, oldID != newID else { return }
        if let child = windowSessions.removeValue(forKey: oldID) {
            windowSessions[newID] = child
            log.info("Migrated child session mapping from window \(oldID, privacy: .public) to \(newID, privacy: .public)")
        }
    }

    private func findExistingWindow(id targetID: CGWindowID, in appAX: AXUIElement) -> AXUIElement? {
        guard targetID != 0 else { return nil }
        for window in allWindows(of: appAX) {
            guard axWindowID(of: window) == targetID,
                  (attribute(window, kAXRoleAttribute) as? String) == "AXWindow" else { continue }
            let subrole = attribute(window, kAXSubroleAttribute) as? String ?? ""
            if subrole == "AXStandardWindow" || subrole.isEmpty {
                return window
            }
        }
        return nil
    }

    private func cgWindowExists(_ targetID: CGWindowID, pid: pid_t) -> Bool {
        guard targetID != 0,
              let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return list.contains {
            ($0[kCGWindowOwnerPID as String] as? Int32) == pid &&
            ($0[kCGWindowNumber as String] as? UInt32) == targetID
        }
    }

    private func sendReopenEvent(to pid: pid_t) -> Bool {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        guard let ae = event.aeDesc else { return false }
        return AESendMessage(ae, nil, AESendMode(kAENoReply), kAEDefaultTimeout) == noErr
    }

    private func openChat(_ action: Action, text: String, question: String, sourceWindowID: CGWindowID) {
        guard !busy, AXIsProcessTrusted() else { permissions(); return }
        let prompt = action.prompt(text, question: question)
        let targetStatus = resolvedTargetStatus()
        guard let application = targetStatus.app else {
            if let missing = targetStatus.missingProfileName {
                let kind = missing == "默认主配置" ? "ChatGPT 实例" : "双开 ChatGPT 实例"
                if missing != "默认主配置", DualChatLauncher.appURL() != nil {
                    busy = true
                    log.notice("Target dual ChatGPT instance offline; offering launcher")
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "SelectionGPT"
                    alert.informativeText = "已绑定的\(kind)（\(missing)）当前未运行。是否立即启动「ChatGPT 双开.app」？"
                    alert.addButton(withTitle: "启动双开 ChatGPT")
                    alert.addButton(withTitle: "复制本次内容")
                    alert.addButton(withTitle: "关闭")
                    let response = alert.runModal()
                    if response == .alertFirstButtonReturn {
                        _ = DualChatLauncher.launch()
                    } else if response == .alertSecondButtonReturn {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                    }
                    busy = false
                } else {
                    fail("已绑定的\(kind)（\(missing)）当前未运行。请先启动该 ChatGPT，或从菜单栏重新绑定。", draft: prompt)
                }
            } else {
                fail("请从菜单栏选择「用鼠标绑定目标 ChatGPT 实例」，再点击目标 ChatGPT 窗口。", draft: prompt)
            }
            return
        }
        busy = true
        let pid = application.processIdentifier
        windowSessions = windowSessions.filter { $0.value.targetPID == pid }
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.5)
        enableRendererAccessibility(appAX)

        if sourceWindowID != 0, let existingBinding = windowSessions[sourceWindowID] {
            // Case A: Bound ChatGPT window is still open or minimized.
            if let existingWin = findExistingWindow(id: existingBinding.chatWindowID, in: appAX) {
                log.notice("Reusing bound ChatGPT window \(existingBinding.chatWindowID, privacy: .public) for source window \(sourceWindowID, privacy: .public)")
                status.button?.toolTip = "正在切回当前窗口对应的 ChatGPT 会话"
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: existingWin, pid: pid)
                if (attribute(existingWin, kAXMinimizedAttribute) as? Bool) == true {
                    _ = AXUIElementSetAttributeValue(existingWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                waitForExistingWindowComposer(application: application, appAX: appAX, window: existingWin,
                                              sourceWindowID: sourceWindowID, focusAttempts: 0,
                                              prompt: prompt, remaining: 35)
                return
            }

            // Case B: Bound window was closed as the last window and hidden offscreen by Electron.
            let openStdWindows = allWindows(of: appAX).filter { isStandardOpenWindow($0) }
            if openStdWindows.isEmpty && cgWindowExists(existingBinding.chatWindowID, pid: pid) {
                log.notice("Unhiding closed last ChatGPT window \(existingBinding.chatWindowID, privacy: .public) for source window \(sourceWindowID, privacy: .public)")
                status.button?.toolTip = "正在恢复关闭的 ChatGPT 会话窗口"
                _ = sendReopenEvent(to: pid)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.waitForUnhiddenWindow(application: application, appAX: appAX,
                                                expectedBinding: existingBinding,
                                                sourceWindowID: sourceWindowID,
                                                prompt: prompt, remaining: 12)
                }
                return
            }

            // Case C: Bound window was destroyed while other windows were open -> open a new window and restore session.
            log.notice("Reopening closed ChatGPT session (id=\(existingBinding.conversationID ?? "nil", privacy: .public), title=\(existingBinding.conversationTitle ?? "nil", privacy: .public)) in a new window for source window \(sourceWindowID, privacy: .public)")
            createNewChatWindow(application: application, appAX: appAX, prompt: prompt,
                                sourceWindowID: sourceWindowID, restoreBinding: existingBinding)
            return
        }

        // Case D: First AI action from this source window -> open a brand-new independent ChatGPT window.
        createNewChatWindow(application: application, appAX: appAX, prompt: prompt,
                            sourceWindowID: sourceWindowID, restoreBinding: nil)
    }

    private func waitForUnhiddenWindow(application: NSRunningApplication, appAX: AXUIElement,
                                       expectedBinding: SessionBinding, sourceWindowID: CGWindowID,
                                       prompt: String, remaining: Int) {
        guard busy else { return }
        guard !application.isTerminated else {
            boundApplication = nil
            fail("目标 ChatGPT 实例已退出，请重新绑定。", draft: prompt)
            return
        }
        let pid = application.processIdentifier
        if let restored = findExistingWindow(id: expectedBinding.chatWindowID, in: appAX) {
            log.notice("Unhidden original ChatGPT window \(expectedBinding.chatWindowID, privacy: .public)")
            refreshSessionMetadata(sourceWindowID: sourceWindowID, window: restored, pid: pid)
            waitForExistingWindowComposer(application: application, appAX: appAX, window: restored,
                                          sourceWindowID: sourceWindowID, focusAttempts: 0,
                                          prompt: prompt, remaining: 35)
            return
        }
        let stdWindows = allWindows(of: appAX).filter { isStandardOpenWindow($0) }
        if stdWindows.count == 1 {
            let candidate = stdWindows[0]
            let meta = extractConversationMetadata(from: candidate)
            if (expectedBinding.conversationID != nil && meta.id == expectedBinding.conversationID) ||
               (expectedBinding.conversationID == nil && expectedBinding.conversationTitle != nil && meta.title == expectedBinding.conversationTitle) {
                let newID = axWindowID(of: candidate)
                if newID != 0 {
                    var updated = expectedBinding
                    migrateSourceKey(from: updated.chatWindowID, to: newID)
                    updated.chatWindowID = newID
                    windowSessions[sourceWindowID] = updated
                }
                waitForExistingWindowComposer(application: application, appAX: appAX, window: candidate,
                                              sourceWindowID: sourceWindowID, focusAttempts: 0,
                                              prompt: prompt, remaining: 35)
                return
            }
        }
        guard remaining > 0 else {
            log.notice("Unhide timed out; falling back to creating new window and restoring session")
            createNewChatWindow(application: application, appAX: appAX, prompt: prompt,
                                sourceWindowID: sourceWindowID, restoreBinding: expectedBinding)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.waitForUnhiddenWindow(application: application, appAX: appAX,
                                        expectedBinding: expectedBinding,
                                        sourceWindowID: sourceWindowID,
                                        prompt: prompt, remaining: remaining - 1)
        }
    }

    private func createNewChatWindow(application: NSRunningApplication, appAX: AXUIElement,
                                     prompt: String, sourceWindowID: CGWindowID,
                                     restoreBinding: SessionBinding?) {
        let pid = application.processIdentifier
        let baseline = allWindows(of: appAX)
        status.button?.toolTip = restoreBinding == nil
            ? "正在为 PID \(pid) 新建独立 ChatGPT 窗口"
            : "正在新窗口恢复先前的 ChatGPT 会话"
        if triggerNewWindow(in: appAX) {
            log.notice("Triggered New Window in background for pid \(pid, privacy: .public), source=\(sourceWindowID, privacy: .public), baseline=\(baseline.count, privacy: .public)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                self?.waitForNewWindowComposer(application: application, appAX: appAX, baseline: baseline,
                                               trackedWindow: nil, sourceWindowID: sourceWindowID,
                                               restoreBinding: restoreBinding, restoredSession: false,
                                               didToggleSidebar: false, sidebarAttempts: 0,
                                               retriedMenu: false, focusAttempts: 0,
                                               prompt: prompt, remaining: 55)
            }
            return
        }
        log.info("Background New Window trigger unavailable; activating front window only for pid \(pid, privacy: .public), baseline=\(baseline.count, privacy: .public)")
        _ = activateFrontWindowOnly(of: application)
        waitForActivationAndCreateWindow(application: application, appAX: appAX, baseline: baseline,
                                         sourceWindowID: sourceWindowID, restoreBinding: restoreBinding,
                                         prompt: prompt, remaining: 25)
    }

    private func waitForActivationAndCreateWindow(application: NSRunningApplication, appAX: AXUIElement,
                                                  baseline initialBaseline: [AXUIElement],
                                                  sourceWindowID: CGWindowID,
                                                  restoreBinding: SessionBinding?,
                                                  prompt: String, remaining: Int) {
        guard busy else { return }
        guard !application.isTerminated else {
            boundApplication = nil
            fail("目标 ChatGPT 实例已退出，请重新绑定。", draft: prompt)
            return
        }
        let pid = application.processIdentifier
        var baseline = initialBaseline
        appendUniqueWindows(allWindows(of: appAX), into: &baseline)

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            enableRendererAccessibility(appAX)
            appendUniqueWindows(allWindows(of: appAX), into: &baseline)
            if triggerNewWindow(in: appAX) {
                log.notice("Triggered New Window in pid \(pid, privacy: .public), source=\(sourceWindowID, privacy: .public), baseline windows: \(baseline.count, privacy: .public)")
                status.button?.toolTip = "已触发新建窗口，等待新输入框就绪"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                    self?.waitForNewWindowComposer(application: application, appAX: appAX, baseline: baseline,
                                                   trackedWindow: nil, sourceWindowID: sourceWindowID,
                                                   restoreBinding: restoreBinding, restoredSession: false,
                                                   didToggleSidebar: false, sidebarAttempts: 0,
                                                   retriedMenu: false, focusAttempts: 0,
                                                   prompt: prompt, remaining: 55)
                }
                return
            }
            guard remaining > 0 else {
                log.notice("Could not trigger New Window menu item in pid \(pid, privacy: .public)")
                fail("未能在目标 ChatGPT 菜单中触发「新建窗口」，为保护现有对话未自动发送。", draft: prompt)
                return
            }
        } else {
            if remaining == 14 {
                _ = activateFrontWindowOnly(of: application)
            }
            guard remaining > 0 else {
                log.notice("Timed out waiting to activate target ChatGPT pid \(pid, privacy: .public)")
                fail("未能切换到目标 ChatGPT 实例，未自动发送。", draft: prompt)
                return
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.waitForActivationAndCreateWindow(application: application, appAX: appAX, baseline: baseline,
                                                   sourceWindowID: sourceWindowID, restoreBinding: restoreBinding,
                                                   prompt: prompt, remaining: remaining - 1)
        }
    }

    private func postKey(_ key: CGKeyCode, flags: CGEventFlags = [], pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: eventMarker)
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    private func postCommandReturn(pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .privateState),
              let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: true),
              let retDown = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
              let retUp = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false),
              let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: false) else { return false }
        cmdDown.type = .flagsChanged
        cmdDown.flags = .maskCommand
        retDown.flags = .maskCommand
        retUp.flags = .maskCommand
        cmdUp.type = .flagsChanged
        cmdUp.flags = []
        for event in [cmdDown, retDown, retUp, cmdUp] {
            event.setIntegerValueField(.eventSourceUserData, value: eventMarker)
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    private func postClick(at point: CGPoint, pid: pid_t) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: .left) else { return }
        let originalLocation = CGEvent(source: nil)?.location
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: eventMarker)
            event.post(tap: .cghidEventTap)
        }
        if let originalLocation {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                CGWarpMouseCursorPosition(originalLocation)
            }
        }
    }

    private func ref(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
        guard let raw = attribute(element, name),
              CFGetTypeID(raw) == CFArrayGetTypeID(),
              let array = raw as? [AnyObject] else { return [] }
        return array.compactMap { item in
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
            return (item as! AXUIElement)
        }
    }

    private func axPoint(_ element: AXUIElement) -> CGPoint? {
        guard let raw = attribute(element, kAXPositionAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(raw as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func axSize(_ element: AXUIElement) -> CGSize? {
        guard let raw = attribute(element, kAXSizeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(raw as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    private func enableRendererAccessibility(_ appAX: AXUIElement) {
        _ = AXUIElementSetAttributeValue(appAX, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appAX, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    private func appendUniqueWindows(_ source: [AXUIElement], into target: inout [AXUIElement]) {
        for window in source {
            if !target.contains(where: { CFEqual($0, window) }) {
                target.append(window)
            }
        }
    }

    private func allWindows(of appAX: AXUIElement) -> [AXUIElement] {
        var result: [AXUIElement] = []
        appendUniqueWindows(elements(appAX, kAXWindowsAttribute), into: &result)
        if let main = ref(attribute(appAX, kAXMainWindowAttribute)) {
            appendUniqueWindows([main], into: &result)
        }
        if let focused = ref(attribute(appAX, kAXFocusedWindowAttribute)) {
            appendUniqueWindows([focused], into: &result)
        }
        return result
    }

    private func isStandardOpenWindow(_ window: AXUIElement) -> Bool {
        guard (attribute(window, kAXRoleAttribute) as? String) == "AXWindow" else { return false }
        let subrole = attribute(window, kAXSubroleAttribute) as? String ?? ""
        guard subrole == "AXStandardWindow" || subrole.isEmpty else { return false }
        guard (attribute(window, kAXMinimizedAttribute) as? Bool) != true else { return false }
        if let size = axSize(window) {
            guard size.width >= 300, size.height >= 250 else { return false }
        }
        return true
    }

    private func normalizeMenuTitle(_ raw: String) -> String {
        raw.replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func findNewWindowMenuItem(in appAX: AXUIElement) -> (barItem: AXUIElement, menuItem: AXUIElement)? {
        guard let menuBar = ref(attribute(appAX, kAXMenuBarAttribute)) else { return nil }
        let barItems = elements(menuBar, kAXChildrenAttribute)
        guard barItems.count > 1 else { return nil }
        let fileTitles: Set<String> = ["file", "文件", "檔案"]
        let newWindowTitles: Set<String> = ["new window", "新建窗口", "新視窗", "新增視窗"]

        var preferred: [AXUIElement] = []
        var others: [AXUIElement] = []
        for barItem in barItems.dropFirst() {
            let title = normalizeMenuTitle(attribute(barItem, kAXTitleAttribute) as? String ?? "")
            if fileTitles.contains(title) {
                preferred.append(barItem)
            } else {
                others.append(barItem)
            }
        }
        for barItem in preferred + others {
            let submenus = elements(barItem, kAXChildrenAttribute)
                .filter { (attribute($0, kAXRoleAttribute) as? String) == "AXMenu" }
            for submenu in submenus {
                for item in elements(submenu, kAXChildrenAttribute) {
                    let role = attribute(item, kAXRoleAttribute) as? String ?? ""
                    guard role == "AXMenuItem" || role.isEmpty else { continue }
                    let itemTitle = normalizeMenuTitle(attribute(item, kAXTitleAttribute) as? String ?? "")
                    guard newWindowTitles.contains(itemTitle) else { continue }
                    guard (attribute(item, kAXEnabledAttribute) as? Bool) != false else { continue }
                    return (barItem, item)
                }
            }
        }
        return nil
    }

    private func triggerNewWindow(in appAX: AXUIElement, openBarItemFirst: Bool = false) -> Bool {
        guard let found = findNewWindowMenuItem(in: appAX) else { return false }
        if openBarItemFirst {
            _ = AXUIElementPerformAction(found.barItem, kAXPressAction as CFString)
            let err = AXUIElementPerformAction(found.menuItem, kAXPressAction as CFString)
            return err == .success
        }
        return AXUIElementPerformAction(found.menuItem, kAXPressAction as CFString) == .success
    }

    private func isValidMainComposer(_ editor: AXUIElement, in window: AXUIElement) -> Bool {
        let subrole = (attribute(editor, kAXSubroleAttribute) as? String ?? "").lowercased()
        guard !subrole.contains("secure"), !subrole.contains("search") else { return false }
        guard (attribute(editor, kAXEnabledAttribute) as? Bool) != false else { return false }
        let blockedLabels: Set<String> = ["search", "搜索", "search chats", "搜索聊天", "find", "查找", "filter", "筛选"]
        for attr in [kAXDescriptionAttribute, kAXTitleAttribute, "AXPlaceholderValue"] {
            if let text = attribute(editor, attr) as? String {
                let norm = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if blockedLabels.contains(norm) { return false }
            }
        }
        if let size = axSize(editor) {
            guard size.width >= 120, size.height >= 14 else { return false }
        }
        if let pos = axPoint(editor), let winPos = axPoint(window), let winSize = axSize(window) {
            guard pos.x >= winPos.x - 30, pos.x <= winPos.x + winSize.width,
                  pos.y >= winPos.y - 10, pos.y <= winPos.y + winSize.height else { return false }
        }
        return true
    }

    private func findSendButton(in window: AXUIElement) -> (button: AXUIElement, enabled: Bool)? {
        let exactLabels: Set<String> = ["send", "send message", "submit", "发送", "发送消息", "提交", "傳送", "傳送訊息"]
        let skippedRoles: Set<String> = ["AXStaticText", "AXImage", "AXMenuBar", "AXMenu", "AXMenuItem"]
        var stack: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        let maxVisited = 4000
        let maxDepth = 36
        while let (node, depth) = stack.popLast(), visited < maxVisited {
            visited += 1
            let role = attribute(node, kAXRoleAttribute) as? String ?? ""
            if role == "AXButton" {
                for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
                    if let raw = attribute(node, attr) as? String {
                        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if exactLabels.contains(norm) || norm.hasPrefix("send ") || norm.hasPrefix("发送") {
                            let enabled = (attribute(node, kAXEnabledAttribute) as? Bool) != false
                            return (node, enabled)
                        }
                    }
                }
            }
            if depth < maxDepth, !skippedRoles.contains(role), stack.count < 20_000 {
                let nextChildren = elements(node, kAXChildrenAttribute)
                let nextContents = elements(node, kAXContentsAttribute)
                for child in nextChildren + nextContents {
                    stack.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private func findComposer(in window: AXUIElement) -> AXUIElement? {
        let skippedRoles: Set<String> = ["AXStaticText", "AXImage", "AXMenuBar", "AXMenu", "AXMenuItem"]
        var stack: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        let maxVisited = 4000
        let maxDepth = 36
        var best: (element: AXUIElement, score: Int)?
        while let (node, depth) = stack.popLast(), visited < maxVisited {
            visited += 1
            let role = attribute(node, kAXRoleAttribute) as? String ?? ""
            if ["AXTextArea", "AXTextField", "AXTextEntryArea"].contains(role),
               isValidMainComposer(node, in: window) {
                let width = Int(axSize(node)?.width ?? 0)
                if role == "AXTextArea", width >= 220 {
                    return node
                }
                let score = (role == "AXTextArea" ? 10_000 : 0) + width
                if best == nil || score > best!.score {
                    best = (node, score)
                }
            }
            if depth < maxDepth, !skippedRoles.contains(role), stack.count < 20_000 {
                let nextChildren = elements(node, kAXChildrenAttribute)
                let nextContents = elements(node, kAXContentsAttribute)
                for child in nextChildren + nextContents {
                    stack.append((child, depth + 1))
                }
            }
        }
        return best?.element
    }

    private func focusedComposer(pid: pid_t) -> Composer? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.35)
        let systemFocus = ref(attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute))
        let appFocus = ref(attribute(root, kAXFocusedUIElementAttribute))
        let focusedWindow = ref(attribute(root, kAXFocusedWindowAttribute))
        for start in [systemFocus, appFocus].compactMap({ $0 }) {
            var editorPID: pid_t = 0
            guard AXUIElementGetPid(start, &editorPID) == .success, editorPID == pid else { continue }
            var candidate: AXUIElement? = start
            for _ in 0..<12 {
                guard let editor = candidate else { break }
                let role = attribute(editor, kAXRoleAttribute) as? String ?? ""
                let subrole = (attribute(editor, kAXSubroleAttribute) as? String ?? "").lowercased()
                if ["AXTextArea", "AXTextField", "AXTextEntryArea"].contains(role),
                   !subrole.contains("secure"), !subrole.contains("search"),
                   let window = ref(attribute(editor, kAXWindowAttribute)) ??
                                ancestorWindow(of: editor) ?? focusedWindow {
                    if let focusedWindow, !CFEqual(window, focusedWindow) { break }
                    return Composer(editor: editor, window: window)
                }
                if role == "AXWindow" || role == "AXWebArea" { break }
                candidate = ref(attribute(editor, kAXParentAttribute))
            }
        }
        return nil
    }

    private func ancestorWindow(of editor: AXUIElement) -> AXUIElement? {
        var element: AXUIElement? = editor
        for _ in 0..<24 {
            guard let current = element else { return nil }
            if attribute(current, kAXRoleAttribute) as? String == "AXWindow" { return current }
            element = ref(attribute(current, kAXParentAttribute))
        }
        return nil
    }

    private func editorText(_ editor: AXUIElement) -> String? {
        if let value = attribute(editor, kAXValueAttribute) {
            if let text = value as? String { return text }
            if let text = value as? NSAttributedString { return text.string }
        }
        if let count = attribute(editor, "AXNumberOfCharacters") as? NSNumber, count.intValue == 0 { return "" }
        return nil
    }

    private func isGenericChatTitle(_ raw: String) -> Bool {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let generic: Set<String> = ["", "chatgpt", "codex", "new chat", "新建聊天", "新對話", "新增對話", "untitled"]
        return generic.contains(norm)
    }

    private func extractConversationID(from urlString: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "/(c|local)/([A-Za-z0-9_-]{8,})") else { return nil }
        let range = NSRange(urlString.startIndex..<urlString.endIndex, in: urlString)
        guard let match = regex.firstMatch(in: urlString, range: range),
              let matchRange = Range(match.range, in: urlString) else { return nil }
        return String(urlString[matchRange])
    }

    private func axURLString(of element: AXUIElement) -> String? {
        guard let raw = attribute(element, kAXURLAttribute) else { return nil }
        if let url = raw as? URL { return url.absoluteString }
        if let str = raw as? String { return str }
        return nil
    }

    private func extractConversationMetadata(from window: AXUIElement) -> (id: String?, title: String?) {
        var foundID: String?
        var foundTitle: String?
        if let winTitle = (attribute(window, kAXTitleAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !isGenericChatTitle(winTitle) {
            foundTitle = winTitle
        }
        var queue: [AXUIElement] = [window]
        var index = 0
        let maxVisited = 700
        while index < queue.count, index < maxVisited {
            let node = queue[index]
            index += 1
            let role = attribute(node, kAXRoleAttribute) as? String ?? ""
            if role == "AXWebArea" {
                if foundID == nil, let urlStr = axURLString(of: node) {
                    foundID = extractConversationID(from: urlStr)
                }
                if foundTitle == nil,
                   let webTitle = (attribute(node, kAXTitleAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !isGenericChatTitle(webTitle) {
                    foundTitle = webTitle
                }
            }
            if (attribute(node, "AXARIACurrent") as? String) == "page" {
                if foundID == nil, let urlStr = axURLString(of: node) {
                    foundID = extractConversationID(from: urlStr)
                }
                for attr in [kAXDescriptionAttribute, kAXTitleAttribute] {
                    if let candidate = (attribute(node, attr) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !isGenericChatTitle(candidate) {
                        foundTitle = candidate
                        break
                    }
                }
            }
            if queue.count < maxVisited {
                let nextChildren = elements(node, kAXChildrenAttribute)
                let nextContents = elements(node, kAXContentsAttribute)
                for child in nextChildren + nextContents {
                    if queue.count >= maxVisited { break }
                    queue.append(child)
                }
            }
        }
        return (foundID, foundTitle)
    }

    private func refreshSessionMetadata(sourceWindowID: CGWindowID, window: AXUIElement, pid: pid_t) {
        guard sourceWindowID != 0,
              var entry = windowSessions[sourceWindowID],
              entry.targetPID == pid else { return }
        let wid = axWindowID(of: window)
        if wid != 0 && entry.chatWindowID != wid {
            migrateSourceKey(from: entry.chatWindowID, to: wid)
            entry.chatWindowID = wid
        }
        let meta = extractConversationMetadata(from: window)
        if let id = meta.id { entry.conversationID = id }
        if let title = meta.title { entry.conversationTitle = title }
        windowSessions[sourceWindowID] = entry
        log.info("Updated session metadata for source=\(sourceWindowID, privacy: .public): chatWin=\(entry.chatWindowID, privacy: .public), id=\(entry.conversationID ?? "nil", privacy: .public), title=\(entry.conversationTitle ?? "nil", privacy: .public)")
    }

    private func scheduleMetadataHarvest(sourceWindowID: CGWindowID, window: AXUIElement, pid: pid_t) {
        guard sourceWindowID != 0 else { return }
        for delay in [1.2, 3.5, 7.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self,
                      let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
                let appAX = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appAX, 0.35)
                let targetWID = self.axWindowID(of: window)
                let windows = self.allWindows(of: appAX)
                if let matched = windows.first(where: {
                    CFEqual($0, window) || (targetWID != 0 && self.axWindowID(of: $0) == targetWID)
                }) {
                    self.refreshSessionMetadata(sourceWindowID: sourceWindowID, window: matched, pid: pid)
                }
            }
        }
    }

    private func toggleSidebar(in appAX: AXUIElement) -> Bool {
        guard let menuBar = ref(attribute(appAX, kAXMenuBarAttribute)) else { return false }
        let barItems = elements(menuBar, kAXChildrenAttribute)
        guard barItems.count > 1 else { return false }
        let viewTitles: Set<String> = ["view", "视图", "檢視", "显示"]
        let toggleTitles: Set<String> = ["toggle sidebar", "切换侧边栏", "显示侧边栏", "隱藏側邊欄", "顯示側邊欄", "切換側邊欄"]

        var preferred: [AXUIElement] = []
        var others: [AXUIElement] = []
        for barItem in barItems.dropFirst() {
            let title = normalizeMenuTitle(attribute(barItem, kAXTitleAttribute) as? String ?? "")
            if viewTitles.contains(title) {
                preferred.append(barItem)
            } else {
                others.append(barItem)
            }
        }
        for barItem in preferred + others {
            let submenus = elements(barItem, kAXChildrenAttribute)
                .filter { (attribute($0, kAXRoleAttribute) as? String) == "AXMenu" }
            for submenu in submenus {
                for item in elements(submenu, kAXChildrenAttribute) {
                    let role = attribute(item, kAXRoleAttribute) as? String ?? ""
                    guard role == "AXMenuItem" || role.isEmpty else { continue }
                    let itemTitle = normalizeMenuTitle(attribute(item, kAXTitleAttribute) as? String ?? "")
                    guard toggleTitles.contains(itemTitle),
                          (attribute(item, kAXEnabledAttribute) as? Bool) != false else { continue }
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    private func supportsPressAction(_ element: AXUIElement) -> Bool {
        var rawActions: CFArray?
        guard AXUIElementCopyActionNames(element, &rawActions) == .success,
              let actions = rawActions as? [String] else { return false }
        return actions.contains(kAXPressAction as String)
    }

    private func selectSidebarConversation(in window: AXUIElement, appAX: AXUIElement,
                                           conversationID: String?, title: String?,
                                           didToggleSidebar: Bool) -> (clicked: Bool, toggledSidebar: Bool) {
        guard let winPos = axPoint(window), let winSize = axSize(window) else { return (false, false) }
        let sidebarMaxX = winPos.x + min(340, winSize.width * 0.48)
        let sidebarMinY = winPos.y + 36
        let lowerTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let titlePrefix = (lowerTitle != nil && lowerTitle!.count >= 8) ? String(lowerTitle!.prefix(12)) : nil

        var queue: [AXUIElement] = [window]
        var index = 0
        let maxVisited = 1200
        var sidebarElementCount = 0
        var matchedElement: AXUIElement?
        var prefixCandidate: AXUIElement?

        while index < queue.count, index < maxVisited {
            let node = queue[index]
            index += 1
            if let pos = axPoint(node), pos.x < sidebarMaxX, pos.y > sidebarMinY {
                if pos.x < winPos.x + 240 {
                    let role = attribute(node, kAXRoleAttribute) as? String ?? ""
                    if role == "AXLink" || role == "AXButton" || role == "AXStaticText" {
                        sidebarElementCount += 1
                    }
                }
                if let conversationID, let urlStr = axURLString(of: node), urlStr.contains(conversationID) {
                    matchedElement = node
                    break
                }
                if let lowerTitle, !lowerTitle.isEmpty {
                    for attr in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
                        if let text = (attribute(node, attr) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                           !text.isEmpty {
                            if text == lowerTitle {
                                matchedElement = node
                                break
                            }
                            if prefixCandidate == nil, let prefix = titlePrefix, text.hasPrefix(prefix) {
                                prefixCandidate = node
                            }
                        }
                    }
                    if matchedElement != nil { break }
                }
            }
            if queue.count < maxVisited {
                let nextChildren = elements(node, kAXChildrenAttribute)
                let nextContents = elements(node, kAXContentsAttribute)
                for child in nextChildren + nextContents {
                    if queue.count >= maxVisited { break }
                    queue.append(child)
                }
            }
        }

        if let hit = matchedElement ?? prefixCandidate {
            var targetRow = hit
            var cursor: AXUIElement? = hit
            for _ in 0..<3 {
                guard let current = cursor else { break }
                let role = attribute(current, kAXRoleAttribute) as? String ?? ""
                if let pos = axPoint(current), pos.x < sidebarMaxX {
                    if role == "AXLink" || role == "AXButton" || supportsPressAction(current) {
                        targetRow = current
                        break
                    }
                }
                cursor = ref(attribute(current, kAXParentAttribute))
            }
            if AXUIElementPerformAction(targetRow, kAXPressAction as CFString) == .success {
                log.notice("Restored session via sidebar AXPress")
                return (true, false)
            }
            if let pos = axPoint(targetRow), let size = axSize(targetRow),
               let app = resolvedTargetApplication() {
                let center = CGPoint(x: pos.x + size.width * 0.5, y: pos.y + size.height * 0.5)
                postClick(at: center, pid: app.processIdentifier)
                log.notice("Restored session via sidebar fallback click")
                return (true, false)
            }
        }

        if !didToggleSidebar && sidebarElementCount < 2 {
            if toggleSidebar(in: appAX) {
                log.notice("Expanded collapsed sidebar to locate closed session")
                return (false, true)
            }
        }
        return (false, false)
    }

    private func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func canonicalText(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func promptsMatch(_ actual: String, _ expected: String) -> Bool {
        let normActual = normalized(actual)
        guard !normActual.isEmpty else { return false }
        return normActual == normalized(expected) || canonicalText(actual) == canonicalText(expected)
    }

    private func waitForExistingWindowComposer(application: NSRunningApplication, appAX: AXUIElement,
                                               window: AXUIElement, sourceWindowID: CGWindowID,
                                               focusAttempts: Int, prompt: String, remaining: Int) {
        guard busy else { return }
        guard !application.isTerminated else {
            boundApplication = nil
            fail("目标 ChatGPT 实例已退出，请重新绑定。", draft: prompt)
            return
        }
        let pid = application.processIdentifier
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            _ = activateFrontWindowOnly(of: application,
                                        allowFullActivateFallback: focusAttempts >= 6 || remaining <= 22)
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }

        if let focused = focusedComposer(pid: pid),
           CFEqual(focused.window, window),
           isValidMainComposer(focused.editor, in: window),
           let value = editorText(focused.editor) {
            guard normalized(value).isEmpty else {
                fail("复用窗口的输入框中已有内容，请先处理草稿。", draft: prompt)
                return
            }
            log.notice("Verified focused composer in reused ChatGPT window (pid \(pid, privacy: .public), source=\(sourceWindowID, privacy: .public))")
            pasteAndSend(prompt, pid: pid, focus: focused, sourceWindowID: sourceWindowID)
            return
        }

        var nextFocusAttempts = focusAttempts
        if let editor = findComposer(in: window) {
            _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(editor, kAXPressAction as CFString)
            nextFocusAttempts += 1
            if nextFocusAttempts >= 2, nextFocusAttempts % 2 == 0,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               let pos = axPoint(editor), let size = axSize(editor) {
                let clickPoint = CGPoint(x: pos.x + min(max(24, size.width * 0.25), 140),
                                         y: pos.y + min(max(10, size.height * 0.5), 22))
                log.info("Posting fallback click to focus reused window composer (attempt \(nextFocusAttempts, privacy: .public))")
                postClick(at: clickPoint, pid: pid)
            }
        }

        guard remaining > 0 else {
            log.notice("Could not focus composer in reused ChatGPT window (pid \(pid, privacy: .public))")
            fail("已切回对应 ChatGPT 窗口，但未能自动聚焦输入框，未自动发送。", draft: prompt)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            self?.waitForExistingWindowComposer(application: application, appAX: appAX, window: window,
                                                sourceWindowID: sourceWindowID,
                                                focusAttempts: nextFocusAttempts,
                                                prompt: prompt, remaining: remaining - 1)
        }
    }

    private func waitForNewWindowComposer(application: NSRunningApplication, appAX: AXUIElement,
                                          baseline: [AXUIElement], trackedWindow: AXUIElement?,
                                          sourceWindowID: CGWindowID, restoreBinding: SessionBinding?,
                                          restoredSession: Bool, didToggleSidebar: Bool,
                                          sidebarAttempts: Int, retriedMenu: Bool,
                                          focusAttempts: Int, prompt: String, remaining: Int) {
        guard busy else { return }
        guard !application.isTerminated else {
            boundApplication = nil
            fail("目标 ChatGPT 实例已退出，请重新绑定。", draft: prompt)
            return
        }
        let pid = application.processIdentifier
        let currentWindows = allWindows(of: appAX)
        var targetWindow: AXUIElement?
        var newlyDiscovered = false
        if let tracked = trackedWindow, currentWindows.contains(where: { CFEqual($0, tracked) }) {
            targetWindow = tracked
        } else {
            targetWindow = currentWindows.first { window in
                !baseline.contains(where: { CFEqual($0, window) }) && isStandardOpenWindow(window)
            }
            if targetWindow != nil { newlyDiscovered = true }
        }
        if newlyDiscovered, let targetWindow {
            enableRendererAccessibility(appAX)
            let newWinID = axWindowID(of: targetWindow)
            if sourceWindowID != 0 {
                if let old = restoreBinding {
                    migrateSourceKey(from: old.chatWindowID, to: newWinID)
                    windowSessions[sourceWindowID] = SessionBinding(
                        targetPID: pid,
                        chatWindowID: newWinID,
                        conversationID: old.conversationID,
                        conversationTitle: old.conversationTitle
                    )
                } else {
                    windowSessions[sourceWindowID] = SessionBinding(
                        targetPID: pid,
                        chatWindowID: newWinID,
                        conversationID: nil,
                        conversationTitle: nil
                    )
                }
            }
            log.notice("Detected new ChatGPT window \(newWinID, privacy: .public) in pid \(pid, privacy: .public), bound to source=\(sourceWindowID, privacy: .public)")
        }

        var nextRetriedMenu = retriedMenu
        var nextFocusAttempts = focusAttempts
        var nextRestoredSession = restoredSession
        var nextDidToggleSidebar = didToggleSidebar
        var nextSidebarAttempts = sidebarAttempts

        if let newWindow = targetWindow {
            _ = AXUIElementSetAttributeValue(newWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(newWindow, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(newWindow, kAXRaiseAction as CFString)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                _ = activateFrontWindowOnly(of: application,
                                            allowFullActivateFallback: focusAttempts >= 6 || remaining <= 22)
                _ = AXUIElementPerformAction(newWindow, kAXRaiseAction as CFString)
            }

            let composerReady = findComposer(in: newWindow) != nil
            if let restore = restoreBinding,
               (restore.conversationID != nil || restore.conversationTitle != nil),
               !restoredSession, composerReady {
                let result = selectSidebarConversation(
                    in: newWindow, appAX: appAX,
                    conversationID: restore.conversationID,
                    title: restore.conversationTitle,
                    didToggleSidebar: didToggleSidebar
                )
                if result.toggledSidebar {
                    nextDidToggleSidebar = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        self?.waitForNewWindowComposer(application: application, appAX: appAX, baseline: baseline,
                                                       trackedWindow: newWindow, sourceWindowID: sourceWindowID,
                                                       restoreBinding: restoreBinding, restoredSession: false,
                                                       didToggleSidebar: true, sidebarAttempts: nextSidebarAttempts,
                                                       retriedMenu: nextRetriedMenu, focusAttempts: nextFocusAttempts,
                                                       prompt: prompt, remaining: max(1, remaining - 1))
                    }
                    return
                }
                if result.clicked {
                    nextRestoredSession = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                        self?.waitForNewWindowComposer(application: application, appAX: appAX, baseline: baseline,
                                                       trackedWindow: newWindow, sourceWindowID: sourceWindowID,
                                                       restoreBinding: restoreBinding, restoredSession: true,
                                                       didToggleSidebar: nextDidToggleSidebar, sidebarAttempts: nextSidebarAttempts,
                                                       retriedMenu: nextRetriedMenu, focusAttempts: 0,
                                                       prompt: prompt, remaining: max(1, remaining - 1))
                    }
                    return
                }
                nextSidebarAttempts += 1
                if nextSidebarAttempts >= 6 {
                    log.notice("Could not locate closed session in sidebar after \(nextSidebarAttempts, privacy: .public) attempts; continuing in new window")
                    nextRestoredSession = true
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        self?.waitForNewWindowComposer(application: application, appAX: appAX, baseline: baseline,
                                                       trackedWindow: newWindow, sourceWindowID: sourceWindowID,
                                                       restoreBinding: restoreBinding, restoredSession: false,
                                                       didToggleSidebar: nextDidToggleSidebar, sidebarAttempts: nextSidebarAttempts,
                                                       retriedMenu: nextRetriedMenu, focusAttempts: nextFocusAttempts,
                                                       prompt: prompt, remaining: max(1, remaining - 1))
                    }
                    return
                }
            }

            if let focused = focusedComposer(pid: pid),
               CFEqual(focused.window, newWindow),
               isValidMainComposer(focused.editor, in: newWindow),
               let value = editorText(focused.editor) {
                guard normalized(value).isEmpty else {
                    fail("新窗口输入框中已有内容，已停止自动发送。", draft: prompt)
                    return
                }
                log.notice("Verified focused composer in new ChatGPT window (pid \(pid, privacy: .public))")
                pasteAndSend(prompt, pid: pid, focus: focused, sourceWindowID: sourceWindowID)
                return
            }

            if let editor = findComposer(in: newWindow) {
                _ = AXUIElementSetAttributeValue(newWindow, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(editor, kAXPressAction as CFString)
                nextFocusAttempts += 1
                if nextFocusAttempts >= 2, nextFocusAttempts % 2 == 0,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                   let pos = axPoint(editor), let size = axSize(editor) {
                    let clickPoint = CGPoint(x: pos.x + min(max(24, size.width * 0.25), 140),
                                             y: pos.y + min(max(10, size.height * 0.5), 22))
                    log.info("Posting fallback click to focus new window composer (attempt \(nextFocusAttempts, privacy: .public))")
                    postClick(at: clickPoint, pid: pid)
                }
            }
        } else if remaining == 43, !retriedMenu {
            log.notice("Retrying New Window menu trigger in pid \(pid, privacy: .public) after front-window activation")
            _ = activateFrontWindowOnly(of: application)
            _ = triggerNewWindow(in: appAX, openBarItemFirst: true)
            nextRetriedMenu = true
        }

        guard remaining > 0 else {
            if targetWindow == nil {
                log.notice("Timed out waiting for new ChatGPT window in pid \(pid, privacy: .public)")
                fail("新建 ChatGPT 窗口超时，未自动发送。", draft: prompt)
            } else {
                log.notice("New ChatGPT window opened but composer could not be focused in pid \(pid, privacy: .public)")
                fail("已新建 ChatGPT 窗口，但未能自动聚焦输入框，未自动发送。", draft: prompt)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            self?.waitForNewWindowComposer(application: application, appAX: appAX, baseline: baseline,
                                           trackedWindow: targetWindow, sourceWindowID: sourceWindowID,
                                           restoreBinding: restoreBinding, restoredSession: nextRestoredSession,
                                           didToggleSidebar: nextDidToggleSidebar, sidebarAttempts: nextSidebarAttempts,
                                           retriedMenu: nextRetriedMenu, focusAttempts: nextFocusAttempts,
                                           prompt: prompt, remaining: remaining - 1)
        }
    }

    private func clipboardSnapshot(_ clipboard: NSPasteboard) -> [NSPasteboardItem] {
        (clipboard.pasteboardItems ?? []).map { item in
            let snapshot = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { snapshot.setData(data, forType: type) }
            }
            return snapshot
        }
    }
    private func pasteAndSend(_ prompt: String, pid: pid_t, focus: Composer, sourceWindowID: CGWindowID) {
        let clipboard = NSPasteboard.general
        let saved = clipboardSnapshot(clipboard)
        clipboard.clearContents()
        guard clipboard.setString(prompt, forType: .string) else {
            clipboard.clearContents()
            if !saved.isEmpty { _ = clipboard.writeObjects(saved) }
            fail("无法写入临时剪贴板。", draft: prompt); return
        }
        let ownChange = clipboard.changeCount
        guard postKey(9, flags: .maskCommand, pid: pid) else {
            restoreClipboard(saved, ownChange: ownChange)
            fail("无法自动粘贴。", draft: prompt); return
        }
        // Only submit after verifying this exact prompt appears in the same editor.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.confirmPaste(prompt, pid: pid, editor: focus.editor, window: focus.window,
                               sourceWindowID: sourceWindowID,
                               saved: saved, ownChange: ownChange, remaining: 20)
        }
    }
    private func restoreClipboard(_ saved: [NSPasteboardItem], ownChange: Int) {
        let clipboard = NSPasteboard.general
        guard clipboard.changeCount == ownChange else { return }
        clipboard.clearContents()
        if !saved.isEmpty { _ = clipboard.writeObjects(saved) }
    }

    private func waitForSubmitReady(_ prompt: String, pid: pid_t, window: AXUIElement,
                                    sourceWindowID: CGWindowID, ticksWaited: Int, remaining: Int) {
        guard busy else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
           let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            _ = activateFrontWindowOnly(of: app)
        }
        if let send = findSendButton(in: window) {
            if send.enabled {
                log.notice("Send button ready after \(ticksWaited, privacy: .public) wait ticks")
                submit(prompt, in: window, pid: pid, sourceWindowID: sourceWindowID)
                return
            }
            if remaining > 0 {
                status.button?.toolTip = "等待新窗口发送按钮就绪"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.waitForSubmitReady(prompt, pid: pid, window: window,
                                             sourceWindowID: sourceWindowID,
                                             ticksWaited: ticksWaited + 1, remaining: remaining - 1)
                }
                return
            }
        } else if ticksWaited < 4, remaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.waitForSubmitReady(prompt, pid: pid, window: window,
                                         sourceWindowID: sourceWindowID,
                                         ticksWaited: ticksWaited + 1, remaining: remaining - 1)
            }
            return
        }
        submit(prompt, in: window, pid: pid, sourceWindowID: sourceWindowID)
    }

    private func focusComposerInWindow(_ window: AXUIElement, pid: pid_t) -> AXUIElement? {
        if let current = focusedComposer(pid: pid), CFEqual(current.window, window),
           isValidMainComposer(current.editor, in: window) {
            return current.editor
        }
        guard let editor = findComposer(in: window) else { return nil }
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(editor, kAXPressAction as CFString)
        return editor
    }

    private func postSubmitShortcut(pid: pid_t) -> Bool {
        let modern = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ChatClient.current.rawValue
        return modern ? postCommandReturn(pid: pid) : postKey(36, flags: [], pid: pid)
    }

    private func submit(_ prompt: String, in window: AXUIElement, pid: pid_t, sourceWindowID: CGWindowID) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
           let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            _ = activateFrontWindowOnly(of: app)
        }
        guard let editor = focusComposerInWindow(window, pid: pid),
              let actual = editorText(editor),
              promptsMatch(actual, prompt) else {
            fail("新窗口输入框或草稿已改变，已停止自动发送。")
            return
        }
        let modern = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ChatClient.current.rawValue
        guard postSubmitShortcut(pid: pid) else {
            fail("内容已填入，但无法触发发送。")
            return
        }
        log.notice("Posted submit shortcut to verified new-window editor, command modifier: \(modern, privacy: .public)")
        status.button?.toolTip = "已按发送快捷键，等待新窗口输入框更新"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.confirmSend(pid: pid, window: window, sourceWindowID: sourceWindowID,
                              prompt: prompt, nilComposerTicks: 0, remaining: 30)
        }
    }

    private func confirmPaste(_ prompt: String, pid: pid_t, editor: AXUIElement, window: AXUIElement,
                              sourceWindowID: CGWindowID,
                              saved: [NSPasteboardItem], ownChange: Int, remaining: Int) {
        guard let focus = focusedComposer(pid: pid),
              CFEqual(focus.window, window),
              isValidMainComposer(focus.editor, in: window) else {
            restoreClipboard(saved, ownChange: ownChange)
            fail("新窗口输入焦点已改变，未自动发送。", draft: prompt); return
        }
        if let actual = editorText(focus.editor) {
            if promptsMatch(actual, prompt) {
                restoreClipboard(saved, ownChange: ownChange)
                log.info("Verified the pasted draft in the new-window editor")
                // Let the desktop composer finish hydrating and processing multiline paste before submitting.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.waitForSubmitReady(prompt, pid: pid, window: window,
                                             sourceWindowID: sourceWindowID,
                                             ticksWaited: 0, remaining: 24)
                }
                return
            }
            if remaining == 12, normalized(actual).isEmpty, NSPasteboard.general.changeCount == ownChange {
                log.notice("Retrying Cmd+V on empty composer")
                _ = focusComposerInWindow(window, pid: pid)
                _ = postKey(9, flags: .maskCommand, pid: pid)
            }
        }
        guard remaining > 0 else {
            restoreClipboard(saved, ownChange: ownChange)
            log.notice("Pasted draft did not match the new-window editor value")
            fail("未能确认新窗口输入框中的文字与本次请求一致，未自动发送。", draft: prompt)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.confirmPaste(prompt, pid: pid, editor: focus.editor, window: window,
                               sourceWindowID: sourceWindowID,
                               saved: saved, ownChange: ownChange, remaining: remaining - 1)
        }
    }
    private func confirmSend(pid: pid_t, window: AXUIElement, sourceWindowID: CGWindowID,
                             prompt: String, nilComposerTicks: Int, remaining: Int) {
        if let focus = focusedComposer(pid: pid), CFEqual(focus.window, window),
           isValidMainComposer(focus.editor, in: window), let actual = editorText(focus.editor) {
            if normalized(actual).isEmpty {
                busy = false
                status.button?.toolTip = "已在新窗口提交并发送"
                log.notice("Composer cleared after submit in new window")
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: window, pid: pid)
                scheduleMetadataHarvest(sourceWindowID: sourceWindowID, window: window, pid: pid)
                return
            }
            if !promptsMatch(actual, prompt) {
                busy = false
                status.button?.toolTip = "已触发发送；输入框内容已改变，不重复发送"
                log.notice("Editor changed after submit; receipt not confirmed")
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: window, pid: pid)
                scheduleMetadataHarvest(sourceWindowID: sourceWindowID, window: window, pid: pid)
                return
            }
        } else if let editor = findComposer(in: window), let actual = editorText(editor) {
            if normalized(actual).isEmpty {
                busy = false
                status.button?.toolTip = "已在新窗口提交并发送"
                log.notice("New-window composer cleared after route transition")
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: window, pid: pid)
                scheduleMetadataHarvest(sourceWindowID: sourceWindowID, window: window, pid: pid)
                return
            }
            if !promptsMatch(actual, prompt) {
                busy = false
                status.button?.toolTip = "已触发发送；输入框内容已改变，不重复发送"
                log.notice("New-window editor changed after submit; receipt not confirmed")
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: window, pid: pid)
                scheduleMetadataHarvest(sourceWindowID: sourceWindowID, window: window, pid: pid)
                return
            }
        } else {
            let nextNilTicks = nilComposerTicks + 1
            if nextNilTicks >= 4 {
                busy = false
                status.button?.toolTip = "已在新窗口触发发送（页面已跳转）"
                log.notice("Composer transitioned after submit; stopping without resend")
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: window, pid: pid)
                scheduleMetadataHarvest(sourceWindowID: sourceWindowID, window: window, pid: pid)
                return
            }
            guard remaining > 0 else {
                busy = false
                status.button?.toolTip = "已触发发送；焦点改变，不重复发送"
                log.notice("Editor focus changed after submit; receipt not confirmed")
                refreshSessionMetadata(sourceWindowID: sourceWindowID, window: window, pid: pid)
                scheduleMetadataHarvest(sourceWindowID: sourceWindowID, window: window, pid: pid)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.confirmSend(pid: pid, window: window, sourceWindowID: sourceWindowID,
                                  prompt: prompt, nilComposerTicks: nextNilTicks, remaining: remaining - 1)
            }
            return
        }
        // Draft is still unchanged in the editor: retry safely before giving up.
        if remaining == 22 {
            log.notice("Retrying Command+Enter in new window")
            _ = focusComposerInWindow(window, pid: pid)
            _ = postSubmitShortcut(pid: pid)
        } else if remaining == 14, let send = findSendButton(in: window), send.enabled {
            log.notice("Pressed enabled Send button as fallback in new window")
            _ = AXUIElementPerformAction(send.button, kAXPressAction as CFString)
        }
        guard remaining > 0 else {
            log.notice("The new-window editor still contains the draft after submit")
            fail("已触发发送，但新窗口输入框仍保留本次文字。未重复发送。")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.confirmSend(pid: pid, window: window, sourceWindowID: sourceWindowID,
                              prompt: prompt, nilComposerTicks: 0, remaining: remaining - 1)
        }
    }
    private func fail(_ message: String, draft: String? = nil) {
        busy = true
        if draft != nil { log.notice("Automatic handoff stopped before confirmed submission") }
        status.button?.toolTip = message
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "SelectionGPT"
        alert.informativeText = message
        if draft != nil { alert.addButton(withTitle: "复制本次内容") }
        alert.addButton(withTitle: draft == nil ? "确定" : "关闭")
        if alert.runModal() == .alertFirstButtonReturn, let draft {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(draft, forType: .string)
        }
        busy = false
    }
}

if CommandLine.arguments.contains("--check-installation") {
    for client in ChatClient.allCases {
        print("\(client.rawValue): \(client.installedURL?.path ?? "未安装")")
    }
    exit(ChatClient.allCases.contains { $0.installedURL != nil } ? 0 : 1)
}

if CommandLine.arguments.contains("--pin-newest-chat-instance") {
    let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: ChatClient.current.rawValue)
        .filter { !$0.isTerminated && $0.activationPolicy != .prohibited && $0.launchDate != nil }
        .sorted { ($0.launchDate ?? .distantPast) > ($1.launchDate ?? .distantPast) }
    guard candidates.count == 2, candidates[0].launchDate != candidates[1].launchDate else {
        print("需要恰好两个可区分启动时间的 ChatGPT 实例。")
        exit(1)
    }
    PinnedChat.save(candidates[0])
    guard PinnedChat.application?.processIdentifier == candidates[0].processIdentifier else { exit(1) }
    print("已指定后启动的 ChatGPT 实例，进程号 \(candidates[0].processIdentifier)。")
    exit(0)
}

if let waitArg = CommandLine.arguments.first(where: { $0.hasPrefix("--wait-pid=") }),
   let oldPID = pid_t(waitArg.dropFirst("--wait-pid=".count)), oldPID > 0 {
    let deadline = Date().addingTimeInterval(4.0)
    while Date() < deadline, kill(oldPID, 0) == 0 {
        usleep(50_000)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
