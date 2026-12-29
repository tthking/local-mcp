import AppKit
import ApplicationServices
import os

let axLog = Logger(subsystem: "local.geminiax.approval-helper", category: "Accessibility")

let geminiBundleID = "com.google.GeminiMacOS"
private let allowButtonIDs: Set<String> = ["tab_stop_允许", "tab_stop_Allow"]
private let denyButtonIDs: Set<String> = [
    "tab_stop_拒绝", "tab_stop_不允许", "tab_stop_Deny", "tab_stop_Don't allow",
    "tab_stop_Do not allow", "tab_stop_Disallow", "tab_stop_取消", "tab_stop_Cancel"
]
private let allowButtonLabels: Set<String> = ["允许", "allow", "允许访问", "allow access", "授予", "grant", "grant access"]
private let denyButtonLabels: Set<String> = ["拒绝", "不允许", "deny", "don't allow", "do not allow", "disallow", "decline", "取消", "cancel"]
private let commandTitles: Set<String> = ["运行命令", "Run command"]
private let inlineCommandLabels: Set<String> = ["命令", "Command"]

func normalizeButtonLabel(_ text: String?) -> String {
    guard let text else { return "" }
    let stripped = text
        .replacingOccurrences(of: #"[⌘↩⏎↵⎋]|\b(?:esc|return|enter)\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return stripped.lowercased()
}

func matchesAllowButton(identifier: String, label: String?) -> Bool {
    if allowButtonIDs.contains(identifier) { return true }
    return allowButtonLabels.contains(normalizeButtonLabel(label))
}

func matchesDenyButton(identifier: String, label: String?) -> Bool {
    if denyButtonIDs.contains(identifier) { return true }
    return denyButtonLabels.contains(normalizeButtonLabel(label))
}

func isPermissionPromptTitle(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 180 else { return false }
    let lower = trimmed.lowercased()
    let chineseSignals = ["访问权限", "授予对", "授权访问", "允许 gemini", "共享信息", "查看和控制", "文件夹权限", "连接文件夹"]
    if chineseSignals.contains(where: { lower.contains($0) }) { return true }
    let englishSignals = ["grant access", "allow access", "access to", "allow gemini", "share information", "connect folder", "folder access", "permission"]
    return englishSignals.contains(where: { lower.contains($0) })
}
private let recentConversationRowCount = 8
let readOnlyCommands = ["/usr/bin/true", "/bin/pwd", "/usr/bin/uname -m"]
let defaultReadOnlyCommands = Set(readOnlyCommands)
let defaultADBSDKRoots: Set<String> = ["Library/Android/sdk", "android-sdk"]

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else {
        return nil
    }
    return result
}

private func axChildTail(_ element: AXUIElement, limit: Int) -> [AXUIElement]? {
    var count = 0
    let attribute = kAXChildrenAttribute as CFString
    if AXUIElementGetAttributeValueCount(element, attribute, &count) == .success {
        if count == 0 { return [] }
        var result: CFArray?
        if AXUIElementCopyAttributeValues(element, attribute, max(0, count - limit), limit, &result) == .success,
           let children = result as? [AXUIElement] {
            return children
        }
    }
    guard let children = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
    return Array(children.suffix(limit))
}

func log(_ message: String) {
    print(message)
    fflush(stdout)
}

func allowsReadOnlyCommand(_ command: String?, allowed: Set<String> = defaultReadOnlyCommands) -> Bool {
    guard let command else { return false }
    if allowed.contains(command) { return true }

    let parts = diagnosticCommandParts(command)
    guard parts.count > 1 else { return false }
    return parts.allSatisfy(allowed.contains)
}

func diagnosticCommandParts(_ command: String) -> [String] {
    let separatorSpacing = CharacterSet(charactersIn: " \t")
    let separators = #"(?:&&|;)(?:[ \t]*\n)*|(?:\n[ \t]*)+"#
    return command.replacingOccurrences(of: separators, with: ";", options: .regularExpression)
        .split(separator: ";", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: separatorSpacing) }
}

func approvalCommandParts(_ command: String, sdkRoots: Set<String>) -> [String] {
    let parts = diagnosticCommandParts(command)
    var grouped: [String] = []
    var index = 0
    while index < parts.count {
        let part = parts[index]
        // Treat known SDK setup statements and their ADB operation as one unit.
        if part.hasPrefix("export "), index + 5 <= parts.count {
            let setupAndADB = parts[index..<(index + 5)].joined(separator: "\n")
            if adbConnection(setupAndADB, sdkRoots: sdkRoots) != nil ||
                adbDeviceListCommand(setupAndADB, sdkRoots: sdkRoots) != nil {
                grouped.append(setupAndADB)
                index += 5
                continue
            }
        }
        grouped.append(part)
        index += 1
    }
    return grouped
}

func canRememberCommand(_ command: String) -> Bool {
    if localDiagnosticOperation(command) != nil { return true }

    let words = command.split(separator: " ", omittingEmptySubsequences: false)
    guard words.count >= 4, words[0] == "adb", words[1] == "-s" else { return false }
    let endpoint = words[2].split(separator: ":", omittingEmptySubsequences: false)
    guard endpoint.count == 2, endpoint[1].utf8.allSatisfy({ (48...57).contains($0) }),
          let port = UInt16(endpoint[1]), port > 0 else { return false }
    let address = endpoint[0].split(separator: ".", omittingEmptySubsequences: false)
    guard address.count == 4, address.allSatisfy({ part in
        !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) } && UInt8(part) != nil
    }) else { return false }
    let arguments = Array(words.dropFirst(3))
    return arguments == ["get-state"] || arguments == ["shell", "wm", "size"] ||
        arguments == ["shell", "wm", "density"]
}

func rememberableCommandParts(_ command: String) -> [String]? {
    let parts = diagnosticCommandParts(command)
    return parts.allSatisfy(canRememberCommand) ? parts : nil
}

func isRememberedCommand(_ command: String, remembered: Set<String>, builtIns: Set<String>) -> Bool {
    guard let parts = rememberableCommandParts(command) else { return false }
    return parts.allSatisfy { remembered.contains($0) || builtIns.contains($0) }
}

// Gemini can flatten line breaks in its accessibility text.
private let adbWorkflowSeparator = #"(?:[ \t]*(?:&&|;)[ \t\n]*|[ \t\n]+)"#
private let adbSDKSetup = [
        #"export[ \t]+ANDROID_HOME="\$HOME/([A-Za-z0-9_./ -]+)""#,
        #"export[ \t]+ANDROID_USER_HOME="\$HOME/\.android""#,
        #"unset[ \t]+ANDROID_PREFS_ROOT"#,
        #"export[ \t]+PATH="\$ANDROID_HOME/platform-tools:\$PATH""#,
].joined(separator: adbWorkflowSeparator) + adbWorkflowSeparator
private let adbConnectionPattern = try! NSRegularExpression(
    pattern: "\\A[ \\t\\n]*(?:\(adbSDKSetup))?adb[ \\t]+connect[ \\t]+([0-9]{1,3}(?:\\.[0-9]{1,3}){3}):([0-9]{1,5})(?:[ \\t]*\\|\\|[ \\t]*true)?(?:\(adbWorkflowSeparator)(adb[ \\t]+devices(?:[ \\t]+(-l))?))?[ \\t\\n]*\\z"
)
private let adbDeviceListPattern = try! NSRegularExpression(
    pattern: "\\A[ \\t\\n]*(?:\(adbSDKSetup))?adb[ \\t]+devices(?:[ \\t]+(-l))?[ \\t\\n]*\\z"
)

func adbDeviceListCommand(_ command: String, sdkRoots: Set<String>) -> String? {
    guard let match = adbDeviceListPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) else {
        return nil
    }
    if let sdkRange = Range(match.range(at: 1), in: command),
       !sdkRoots.contains(String(command[sdkRange])) { return nil }
    return match.range(at: 2).location == NSNotFound ? "adb devices" : "adb devices -l"
}

struct ADBConnection {
    let host: String
    let port: UInt16
    let devicesCommand: String?

    var commands: [String] {
        let connect = "adb connect \(host):\(port)"
        return devicesCommand.map { [connect, $0] } ?? [connect]
    }
}

func adbConnection(_ command: String, sdkRoots: Set<String> = defaultADBSDKRoots) -> ADBConnection? {
    guard let match = adbConnectionPattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
          let hostRange = Range(match.range(at: 2), in: command),
          let portRange = Range(match.range(at: 3), in: command),
          let port = UInt16(command[portRange]), port > 0, String(port) == command[portRange] else { return nil }
    if let sdkRange = Range(match.range(at: 1), in: command),
       !sdkRoots.contains(String(command[sdkRange])) { return nil }
    let host = command[hostRange]
    guard host.split(separator: ".").allSatisfy({ part in
        guard let byte = UInt8(part) else { return false }
        return String(byte) == part
    }) else { return nil }
    let devicesCommand = match.range(at: 4).location == NSNotFound ? nil :
        (match.range(at: 5).location == NSNotFound ? "adb devices" : "adb devices -l")
    return ADBConnection(host: String(host), port: port, devicesCommand: devicesCommand)
}

func adbConnectionHost(_ command: String, sdkRoots: Set<String> = defaultADBSDKRoots) -> String? {
    adbConnection(command, sdkRoots: sdkRoots)?.host
}

func isTrustedADBConnection(_ command: String, hosts: Set<String>, sdkRoots: Set<String> = defaultADBSDKRoots) -> Bool {
    guard !hosts.isEmpty else { return false }
    if let host = adbConnectionHost(command, sdkRoots: sdkRoots) { return hosts.contains(host) }
    return adbDeviceListCommand(command, sdkRoots: sdkRoots) != nil
}

struct Node {
    let element: AXUIElement
    let role: String
    let identifier: String
    let children: [AXUIElement]

    init(_ element: AXUIElement) {
        self.element = element
        let attributes = [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute]
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &result)
        let values = status == .success ? result as? [AnyObject] ?? [] : []
        role = values.count == 3 ? values[0] as? String ?? "" : ""
        identifier = values.count == 3 ? values[1] as? String ?? "" : ""
        children = values.count == 3 ? values[2] as? [AXUIElement] ?? [] : []
    }

    var label: String? {
        for attribute in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let value = axValue(element, attribute) as? String, !value.isEmpty { return value }
        }
        return nil
    }

    var recentChildren: ArraySlice<AXUIElement> {
        switch role {
        case kAXListRole, kAXTableRole, kAXOutlineRole:
            return children.suffix(14)
        default:
            return children[...]
        }
    }
}

enum PromptKind: Equatable {
    case command
    case permission(title: String)
}

struct Prompt {
    let card: AXUIElement
    let allow: AXUIElement
    let kind: PromptKind
    let command: String?

    var permissionTitle: String? {
        if case .permission(let title) = kind { return title }
        return nil
    }

    init?(card: AXUIElement, children: [Node]) {
        let flattened = Self.collectCardNodes(from: children)
        let buttons = flattened.filter { $0.role == kAXButtonRole }
        let allow = buttons.filter { matchesAllowButton(identifier: $0.identifier, label: $0.label) }
        let deny = buttons.filter { matchesDenyButton(identifier: $0.identifier, label: $0.label) }
        guard allow.count == 1, deny.count == 1 else { return nil }

        let texts = flattened.compactMap { node -> String? in
            guard node.role == kAXHeadingRole || node.role == kAXStaticTextRole else { return nil }
            return node.label
        }

        if texts.contains(where: { commandTitles.contains($0) }) {
            self.card = card
            self.allow = allow[0].element
            self.kind = .command
            self.command = Self.readCommand(from: children) ?? Self.readCommand(from: flattened)
            return
        }

        if let title = texts.first(where: isPermissionPromptTitle) {
            self.card = card
            self.allow = allow[0].element
            self.kind = .permission(title: title)
            self.command = nil
            return
        }

        return nil
    }

    private static func collectCardNodes(from directChildren: [Node]) -> [Node] {
        var collected: [Node] = []
        var stack: [(node: Node, depth: Int)] = directChildren.reversed().map { ($0, 0) }
        var visited = 0
        while let (node, depth) = stack.popLast(), visited < 48 {
            visited += 1
            collected.append(node)
            guard depth < 3, !node.children.isEmpty else { continue }
            // Do not descend into conversation rows or nested tables/lists to avoid matching outer containers.
            guard node.role == kAXGroupRole || node.role == kAXSplitGroupRole || node.role == kAXSheetRole else { continue }
            for child in node.children.prefix(16).reversed() {
                let childNode = Node(child)
                if childNode.role != kAXRowRole && childNode.role != kAXListRole && childNode.role != kAXTableRole {
                    stack.append((childNode, depth + 1))
                }
            }
        }
        return collected
    }

    private static func readCommand(from children: [Node]) -> String? {
        let scrollAreas = children.filter { $0.role == kAXScrollAreaRole }
        if scrollAreas.count == 1 {
            let text = scrollAreas[0].children.map(Node.init).filter { $0.role == kAXStaticTextRole }
            return text.count == 1 ? text[0].label : nil
        }
        guard scrollAreas.isEmpty else { return nil }

        let markers = children.indices.filter { index in
            let node = children[index]
            guard node.role == kAXStaticTextRole, node.children.isEmpty, let label = node.label else { return false }
            return inlineCommandLabels.contains(label)
        }
        guard markers.count == 1, let marker = markers.first, children.indices.contains(marker + 1) else { return nil }
        let body = children[marker + 1]
        guard body.role == kAXStaticTextRole, body.children.isEmpty,
              let value = axValue(body.element, kAXValueAttribute) as? String, !value.isEmpty else { return nil }
        return value
    }

    func recheck(command: String) -> Prompt? {
        let children = Node(card).children.map(Node.init)
        guard let current = Prompt(card: card, children: children),
              CFEqual(current.allow, allow),
              let currentCommand = current.command,
              command.utf8.elementsEqual(currentCommand.utf8) else { return nil }
        return current
    }

    func recheckPermission(title: String) -> Prompt? {
        let children = Node(card).children.map(Node.init)
        guard let current = Prompt(card: card, children: children),
              CFEqual(current.allow, allow),
              let currentTitle = current.permissionTitle,
              title.utf8.elementsEqual(currentTitle.utf8) else { return nil }
        return current
    }
}

enum ReviewTarget {
    case geminiCard(Prompt)
    case localScript(MarkedLocalScript)
}

struct CommandReview {
    let target: ReviewTarget
    let command: String
    let isPermissionPrompt: Bool

    init(prompt: Prompt, command: String) {
        self.target = .geminiCard(prompt)
        self.command = command
        self.isPermissionPrompt = false
    }

    init(permissionPrompt: Prompt, title: String) {
        self.target = .geminiCard(permissionPrompt)
        self.command = title
        self.isPermissionPrompt = true
    }

    init(localScript: MarkedLocalScript) {
        self.target = .localScript(localScript)
        self.command = localScript.command
        self.isPermissionPrompt = false
    }

    var isLocalScript: Bool {
        if case .localScript = target { return true }
        return false
    }

    var localScript: MarkedLocalScript? {
        if case .localScript(let script) = target { return script }
        return nil
    }

    func matches(_ other: CommandReview) -> Bool {
        switch (target, other.target) {
        case (.geminiCard(let a), .geminiCard(let b)):
            return CFEqual(a.allow, b.allow) && command.utf8.elementsEqual(other.command.utf8)
        case (.localScript(let a), .localScript(let b)):
            return a.id == b.id
        default:
            return false
        }
    }

    var displayCommand: String {
        var review = ""
        for scalar in command.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                if scalar == "\n" || scalar == "\t" {
                    review.unicodeScalars.append(scalar)
                } else {
                    review += "\\u{\(String(scalar.value, radix: 16))}"
                }
            default:
                review.unicodeScalars.append(scalar)
            }
        }
        return review
    }
}

enum ApprovalResult {
    case changed
    case pressed(AXError, dismissed: Bool)
}

private struct Conversation {
    let scrollArea: AXUIElement
    let rowContainer: AXUIElement
    let rows: [Node]
}

struct SidebarConversation {
    let id: String
    let title: String
    let description: String
    let isWaiting: Bool
    let isActiveTask: Bool
    let isCurrent: Bool
    let element: AXUIElement
}

final class Monitor {
    private let application: AXUIElement
    private let autoAllowReadOnly: Bool
    private let onPrompts: ((Int, [CommandReview]) -> Void)?
    private var observer: AXObserver?
    private var pollTimer: DispatchSourceTimer?
    private var watched: [AXUIElement] = []
    private var handled: [AXUIElement] = []
    private var pressed: [CommandReview] = []
    private var cachedReplyScripts: [String: [MarkedLocalScript]] = [:]
    private static let inspectedRepliesKey = "inspectedMarkedReplyHashes"
    private var inspectedReplyHashes: [String] = UserDefaults.standard.stringArray(forKey: inspectedRepliesKey) ?? []
    private let work = DispatchQueue(label: "GeminiAX.accessibility", autoreleaseFrequency: .workItem)
    private let approvals = DispatchQueue(label: "GeminiAX.approvals", qos: .userInitiated,
                                          autoreleaseFrequency: .workItem)
    private var scanScheduled = false
    private var rescanRequested = false
    private var initial = true

    init(pid: pid_t, autoAllowReadOnly: Bool, onPrompts: ((Int, [CommandReview]) -> Void)? = nil) {
        self.application = AXUIElementCreateApplication(pid)
        self.autoAllowReadOnly = autoAllowReadOnly
        self.onPrompts = onPrompts
        AXUIElementSetMessagingTimeout(application, 0.5)
    }

    deinit { stopObserving() }

    func stopObserving() {
        pollTimer?.cancel()
        pollTimer = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    func observe(pid: pid_t) -> Bool {
        var result: AXObserver?
        let status = AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<Monitor>.fromOpaque(context).takeUnretainedValue().scheduleScan()
        }, &result)
        guard status == .success, let result else {
            log("创建 AXObserver 失败（\(status.rawValue)）")
            return false
        }
        observer = result
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
        let supported = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                         kAXFocusedUIElementChangedNotification, kAXLayoutChangedNotification, kAXCreatedNotification].filter {
            AXObserverAddNotification(result, application, $0 as CFString, context) == .success
        }
        // Fallback low-frequency timer so prompts appearing without AX notifications are still caught.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            self?.scheduleScan()
        }
        timer.resume()
        pollTimer = timer
        log("已连接 Gemini（PID \(pid)），应用级 AX 通知 \(supported.count) 项。")
        return true
    }

    func scheduleScan() {
        guard !scanScheduled else {
            rescanRequested = true
            return
        }
        scanScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.work.async {
                self.scan()
                DispatchQueue.main.async {
                    self.scanScheduled = false
                    if self.rescanRequested {
                        self.rescanRequested = false
                        self.scheduleScan()
                    }
                }
            }
        }
    }

    private let containerNotifications = [kAXLayoutChangedNotification, kAXRowCountChangedNotification,
                                          kAXValueChangedNotification, kAXCreatedNotification,
                                          kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification]
    private let observableRoles: Set<String> = [kAXWindowRole, kAXListRole, kAXTableRole, kAXOutlineRole, kAXScrollAreaRole, kAXSplitGroupRole]

    private func findConversation(in window: Node) -> Conversation? {
        let branches: Set<String> = [kAXWindowRole, kAXGroupRole, kAXSplitGroupRole, kAXScrollAreaRole]
        let rowContainers: Set<String> = [kAXGroupRole, kAXListRole, kAXTableRole]
        var stack = [window]
        var emptyConversation: Conversation?
        for _ in 0..<40 {
            guard let node = stack.popLast() else { break }
            if node.role == kAXScrollAreaRole {
                for contents in node.children {
                    guard let role = axValue(contents, kAXRoleAttribute) as? String, rowContainers.contains(role),
                          let children = axChildTail(contents, limit: recentConversationRowCount + 1) else { continue }
                    let items = children.map(Node.init)
                    let rows = items.filter { $0.role == kAXRowRole }
                    let candidate = Conversation(scrollArea: node.element, rowContainer: contents, rows: rows)
                    if items.isEmpty {
                        emptyConversation = emptyConversation ?? candidate
                    } else if !rows.isEmpty && items.allSatisfy({ $0.role == kAXRowRole || $0.role == kAXColumnRole }) {
                        return candidate
                    }
                }
                continue
            }
            stack.append(contentsOf: node.children.suffix(12).map(Node.init).filter {
                branches.contains($0.role) && !$0.children.isEmpty
            })
        }
        return emptyConversation
    }

    private func markedScript(in node: Node) -> MarkedLocalScript? {
        guard node.role == kAXStaticTextRole || node.role == kAXTextAreaRole else { return nil }
        guard let text = (axValue(node.element, kAXValueAttribute) as? String) ?? node.label,
              text.contains("# gemini-ax:run") else { return nil }
        return extractMarkedLocalScript(from: text)
    }

    private func runOnMain<T>(_ block: () -> T) -> T {
        if Thread.isMainThread { return block() }
        return DispatchQueue.main.sync(execute: block)
    }

    private func copyMarkdownFromReplyButton(_ copyButton: AXUIElement) -> String? {
        let (previousString, previousChangeCount): (String?, Int) = runOnMain {
            let pb = NSPasteboard.general
            return (pb.string(forType: .string), pb.changeCount)
        }
        AXUIElementSetMessagingTimeout(copyButton, 1.5)
        let status = AXUIElementPerformAction(copyButton, kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else {
            axLog.notice("copy-button AXPress failed: \(status.rawValue, privacy: .public)")
            return nil
        }
        var copied: String?
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.05)
            let result: String? = runOnMain {
                let pb = NSPasteboard.general
                guard pb.changeCount != previousChangeCount else { return nil }
                return pb.string(forType: .string)
            }
            if let result {
                copied = result
                break
            }
        }
        runOnMain {
            if let previousString {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(previousString, forType: .string)
            }
        }
        return copied
    }

    private func recordInspectedReply(_ replyID: String) {
        guard onPrompts != nil, !inspectedReplyHashes.contains(replyID) else { return }
        inspectedReplyHashes.append(replyID)
        if inspectedReplyHashes.count > 100 {
            inspectedReplyHashes = Array(inspectedReplyHashes.suffix(100))
        }
        UserDefaults.standard.set(inspectedReplyHashes, forKey: Self.inspectedRepliesKey)
    }

    private func findRecentItems(in conversation: Conversation, watching containers: inout [AXUIElement]) -> (prompt: Prompt?, scripts: [MarkedLocalScript]) {
        let branches: Set<String> = [kAXRowRole, kAXCellRole, kAXGroupRole, kAXScrollAreaRole, kAXListRole]
        containers.append(conversation.scrollArea)
        containers.append(conversation.rowContainer)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        var foundPrompt: Prompt?
        var scripts: [MarkedLocalScript] = []
        var seenScriptIDs: Set<String> = []
        for (offset, row) in conversation.rows.reversed().enumerated() {
            let watchRow = offset < 5
            var remainingWatches = 6
            var stack = [row]
            let budget = watchRow ? 120 : 32
            var markedReplyText: String?
            var copyResponseButton: AXUIElement?
            for _ in 0..<budget {
                guard ProcessInfo.processInfo.systemUptime < deadline, let node = stack.popLast() else { break }
                if watchRow, remainingWatches > 0 {
                    containers.append(node.element)
                    remainingWatches -= 1
                }
                if watchRow {
                    if let script = markedScript(in: node), seenScriptIDs.insert(script.id).inserted {
                        scripts.append(script)
                    }
                    if node.role == kAXButtonRole {
                        if node.identifier == "copy-button" {
                            copyResponseButton = node.element
                        } else if node.identifier.contains("code-widget-copy-button"),
                                  let label = node.label, label.contains("gemini-ax:run") {
                            markedReplyText = label
                        }
                    }
                }
                guard !node.children.isEmpty else { continue }
                let children = node.children.suffix(watchRow ? 24 : 14).map(Node.init)
                if foundPrompt == nil, let prompt = Prompt(card: node.element, children: children) {
                    containers.append(node.element)
                    foundPrompt = prompt
                }
                stack.append(contentsOf: children.filter { child in
                    if watchRow && (child.role == kAXStaticTextRole || child.role == kAXTextAreaRole || child.role == kAXButtonRole) {
                        return true
                    }
                    return branches.contains(child.role) && (watchRow || !child.children.isEmpty)
                })
            }
            if watchRow, let replyText = markedReplyText, let copyButton = copyResponseButton {
                let replyID = localScriptHash(replyText)
                if let cached = cachedReplyScripts[replyID] {
                    for script in cached where seenScriptIDs.insert(script.id).inserted {
                        scripts.append(script)
                    }
                } else if onPrompts == nil || !inspectedReplyHashes.contains(replyID) {
                    if let markdown = copyMarkdownFromReplyButton(copyButton) {
                        recordInspectedReply(replyID)
                        let extracted = extractMarkedLocalScripts(fromMarkdown: markdown)
                        cachedReplyScripts[replyID] = extracted
                        if onPrompts == nil {
                            let sample = markdown.replacingOccurrences(of: "\n", with: "\\n").prefix(140)
                            log("copy-button 提取成功，共找到 \(extracted.count) 条标记脚本，内容前段：\(sample)")
                        }
                        for script in extracted where seenScriptIDs.insert(script.id).inserted {
                            scripts.append(script)
                        }
                    } else if onPrompts == nil {
                        log("copy-button AXPress 未获取到剪贴板内容。")
                    }
                }
            }
            if foundPrompt != nil && offset >= 4 { break }
        }
        return (foundPrompt, scripts)
    }

    private func findPrompts() -> (windowCount: Int, containers: [AXUIElement], prompts: [Prompt], scripts: [MarkedLocalScript]) {
        let windows = axValue(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var containers: [AXUIElement] = []
        var prompts: [Prompt] = []
        var scripts: [MarkedLocalScript] = []
        var seenScriptIDs: Set<String> = []
        for window in windows {
            let root = Node(window)
            var skipConversationScrollArea: AXUIElement?
            var foundInConversation = false
            if let conversation = findConversation(in: root) {
                containers.append(window)
                let found = findRecentItems(in: conversation, watching: &containers)
                if let prompt = found.prompt {
                    prompts.append(prompt)
                    foundInConversation = true
                }
                for script in found.scripts where seenScriptIDs.insert(script.id).inserted {
                    scripts.append(script)
                }
                skipConversationScrollArea = conversation.scrollArea
                if foundInConversation {
                    continue
                }
            }
            // Also scan sheets and non-conversation regions (e.g. floating permission cards above input).
            let started = ProcessInfo.processInfo.systemUptime
            var stack = [root]
            var remaining = skipConversationScrollArea == nil ? 220 : 120
            while let node = stack.popLast(), remaining > 0,
                  ProcessInfo.processInfo.systemUptime - started < 1.2 {
                if let skip = skipConversationScrollArea, CFEqual(node.element, skip) {
                    continue
                }
                remaining -= 1
                if skipConversationScrollArea == nil,
                   let script = markedScript(in: node), seenScriptIDs.insert(script.id).inserted {
                    scripts.append(script)
                }
                guard !node.children.isEmpty else { continue }
                if observableRoles.contains(node.role) || node.children.count > 12 {
                    containers.append(node.element)
                }
                // Gemini appends new conversation rows after the history.
                let children = node.recentChildren.map(Node.init)
                if let prompt = Prompt(card: node.element, children: children) {
                    prompts.append(prompt)
                    containers.append(node.element)
                    break
                }
                stack.append(contentsOf: children.filter { !$0.children.isEmpty || $0.role == kAXStaticTextRole || $0.role == kAXTextAreaRole })
            }
        }
        return (windows.count, containers, prompts, scripts)
    }

    func scan() {
        let (windowCount, containers, prompts, scripts) = findPrompts()
        if initial {
            log("已扫描 \(windowCount) 个 Gemini 窗口，找到 \(prompts.count) 张命令确认卡片。")
            initial = false
        }
        handled = handled.filter { button in prompts.contains { CFEqual($0.allow, button) } }
        var reviews: [CommandReview] = []
        var cardCount = 0
        for prompt in prompts {
            let wasHandled = handled.contains { CFEqual($0, prompt.allow) }
            if !wasHandled, autoAllowReadOnly, let command = prompt.command,
               allowsReadOnlyCommand(command), let current = prompt.recheck(command: command),
               (axValue(current.allow, kAXEnabledAttribute) as? Bool) == true {
                handled.append(current.allow)
                let result = AXUIElementPerformAction(current.allow, kAXPressAction as CFString)
                if result == .success {
                    log("已向 Gemini 发送「允许」：\(command)")
                    continue
                }
                log("AXPress 返回 \(result.rawValue)，请在 Gemini 中核对状态。")
            } else if !wasHandled {
                handled.append(prompt.allow)
                log("Gemini 有一条运行命令等待人工审核。")
            }

            if let title = prompt.permissionTitle {
                cardCount += 1
                reviews.append(CommandReview(permissionPrompt: prompt, title: title))
            } else {
                cardCount += 1
                if let command = prompt.command {
                    reviews.append(CommandReview(prompt: prompt, command: command))
                }
            }
        }
        for script in scripts {
            reviews.append(CommandReview(localScript: script))
        }
        if let onPrompts {
            let readableCards = reviews.filter { !$0.isLocalScript }.count
            if cardCount > readableCards {
                axLog.notice("Gemini command card found without readable command text")
            }
            DispatchQueue.main.async { onPrompts(cardCount, reviews) }
        }
        updateSubscriptions(containers)
    }

    func listSidebarConversations() -> [SidebarConversation] {
        guard let windows = axValue(application, kAXWindowsAttribute) as? [AXUIElement],
              let window = windows.first else { return [] }
        let rawWinTitle = ((axValue(window, kAXTitleAttribute) as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let activeTitle: String = {
            if rawWinTitle.hasPrefix("Gemini - ") {
                return String(rawWinTitle.dropFirst("Gemini - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return rawWinTitle
        }()

        var results: [SidebarConversation] = []
        var visited = 0
        let maxNodes = 1200

        func walk(_ element: AXUIElement, depth: Int) {
            if depth > 12 || visited >= maxNodes { return }
            visited += 1
            let role = (axValue(element, kAXRoleAttribute) as? String) ?? ""
            let id = (axValue(element, kAXIdentifierAttribute) as? String) ?? ""
            let desc = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""

            if role == "AXButton" && id.hasPrefix("sidebar.conversation.") {
                let lower = desc.lowercased()
                let isWaiting = lower.contains("需要注意") || lower.contains("等待输入") ||
                    lower.contains("需要输入") || lower.contains("需要确认") || lower.contains("待确认") ||
                    lower.contains("needs attention") || lower.contains("waiting for input") ||
                    lower.contains("needs input")
                let isActive = isWaiting || lower.contains("进行中") || lower.contains("in progress")
                var cleanTitle = desc.trimmingCharacters(in: .whitespacesAndNewlines)
                for sep in ["，", ","] {
                    if let range = cleanTitle.range(of: sep, options: .backwards) {
                        let tail = cleanTitle[range.upperBound...].lowercased()
                        if tail.contains("进行中") || tail.contains("注意") || tail.contains("等待") ||
                            tail.contains("需要") || tail.contains("progress") ||
                            tail.contains("attention") || tail.contains("waiting") || tail.contains("needs") {
                            cleanTitle = String(cleanTitle[..<range.lowerBound])
                        }
                    }
                }
                cleanTitle = cleanTitle.trimmingCharacters(in: CharacterSet(charactersIn: "“”\"' "))
                let isSelected = (axValue(element, kAXSelectedAttribute) as? Bool) == true
                let isCurrent = isSelected || (!activeTitle.isEmpty && !cleanTitle.isEmpty && (cleanTitle == activeTitle || activeTitle.hasPrefix(cleanTitle) || cleanTitle.hasPrefix(activeTitle)))
                results.append(SidebarConversation(
                    id: id,
                    title: cleanTitle.isEmpty ? id : cleanTitle,
                    description: desc,
                    isWaiting: isWaiting,
                    isActiveTask: isActive,
                    isCurrent: isCurrent,
                    element: element
                ))
                return
            }

            if role == "AXWebArea" || role == "AXTextArea" || role == "AXHeading" || role == "AXStaticText" {
                return
            }
            for child in (axValue(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                walk(child, depth: depth + 1)
                if visited >= maxNodes { break }
            }
        }

        walk(window, depth: 0)
        return results
    }

    func pressSidebarConversation(id: String) -> Bool {
        guard let target = listSidebarConversations().first(where: { $0.id == id }) else {
            axLog.notice("Sidebar conversation not found: \(id, privacy: .public)")
            return false
        }
        let status = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
        axLog.notice("Sidebar AXPress \(id, privacy: .public) returned \(status.rawValue, privacy: .public)")
        // Gemini's SwiftUI sidebar AXButton performs the switch even when AXPress returns .failure (-25200) or .cannotComplete.
        return status == .success || status == .failure || status == .cannotComplete
    }

    private func reviewCandidate() -> (count: Int, review: CommandReview?) {
        let prompts = findPrompts().prompts
        guard prompts.count == 1, let prompt = prompts.first else {
            return (prompts.count, nil)
        }
        if let command = prompt.command {
            return (1, CommandReview(prompt: prompt, command: command))
        }
        if let title = prompt.permissionTitle {
            return (1, CommandReview(permissionPrompt: prompt, title: title))
        }
        return (prompts.count, nil)
    }

    private func recheckPrompt(_ prompt: Prompt, review: CommandReview) -> Prompt? {
        if review.isPermissionPrompt {
            return prompt.recheckPermission(title: review.command)
        }
        return prompt.recheck(command: review.command)
    }

    private func pressReviewedPrompt(_ review: CommandReview) -> ApprovalResult {
        guard case .geminiCard(let prompt) = review.target else { return .changed }
        let current: Prompt
        if let original = recheckPrompt(prompt, review: review) {
            current = original
        } else {
            let latest = findPrompts().prompts.filter {
                CFEqual($0.card, prompt.card) ||
                    (CFEqual($0.allow, prompt.allow))
            }
            guard latest.count == 1, let refreshed = latest.first.flatMap({ recheckPrompt($0, review: review) }) else {
                axLog.notice("Review target changed before AXPress")
                return .changed
            }
            current = refreshed
        }
        let attempt = review.isPermissionPrompt
            ? CommandReview(permissionPrompt: current, title: review.command)
            : CommandReview(prompt: current, command: review.command)
        guard !pressed.contains(where: attempt.matches) else { return .changed }
        guard (axValue(current.allow, kAXEnabledAttribute) as? Bool) == true else {
            axLog.notice("Allow button unavailable before AXPress")
            return .pressed(.invalidUIElement, dismissed: false)
        }
        AXUIElementSetMessagingTimeout(current.allow, 2)
        let result = AXUIElementPerformAction(current.allow, kAXPressAction as CFString)
        axLog.notice("AXPress returned \(result.rawValue, privacy: .public)")
        guard result == .success || result == .cannotComplete else {
            return .pressed(result, dismissed: false)
        }
        for _ in 0..<6 {
            var roleValue: CFTypeRef?
            let buttonState = AXUIElementCopyAttributeValue(current.allow, kAXRoleAttribute as CFString, &roleValue)
            if buttonState == .invalidUIElement || recheckPrompt(current, review: review) == nil {
                pressed = Array(pressed.suffix(63)) + [attempt]
                axLog.notice("Approved card dismissed")
                return .pressed(result, dismissed: true)
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        return .pressed(result, dismissed: false)
    }

    func approveReview(_ review: CommandReview, completion: @escaping (ApprovalResult) -> Void) {
        approvals.async {
            let result = self.pressReviewedPrompt(review)
            DispatchQueue.main.async { completion(result) }
        }
    }

    func approveOnce() -> Int32 {
        let (count, candidate) = reviewCandidate()
        guard let candidate else {
            log("需要恰好一张可读取命令文本的 Gemini 确认卡片。当前找到 \(count) 张。")
            return 69
        }

        log("Gemini 卡片的命令文本\n\n\(candidate.displayCommand)\n")
        log("请核对 Gemini 中的完整命令。输入 ALLOW 并回车，仅确认这一张卡片。")
        guard readLine() == "ALLOW" else {
            log("已退出。")
            return 1
        }

        switch pressReviewedPrompt(candidate) {
        case .changed:
            log("卡片已变化或按钮不可用。")
            return 75
        case .pressed(let result, let dismissed):
            log("向当前 Gemini 卡片的「允许」发送了一次 AXPress，返回码 \(result.rawValue)。")
            if dismissed {
                log("已确认原命令卡片消失。请在 Gemini 查看脚本执行结果。")
                return 0
            }
            log("尚未确认卡片关闭，请在 Gemini 中查看当前状态。")
            return 75
        }
    }

    func inspectRecentAX() {
        let windows = axValue(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        log("扫描到 \(windows.count) 个 Gemini 窗口：")
        for (wIndex, window) in windows.enumerated() {
            let root = Node(window)
            guard let conversation = findConversation(in: root) else {
                log("窗口 \(wIndex)：未找到标准会话容器")
                continue
            }
            log("窗口 \(wIndex)：找到会话容器，最近 \(conversation.rows.count) 行")
            for (rIndex, row) in conversation.rows.enumerated() {
                var stack: [(node: Node, depth: Int)] = [(row, 0)]
                var visited = 0
                var hasCodeWidget = false
                var lines: [String] = []
                while let (node, depth) = stack.popLast(), visited < 200 {
                    visited += 1
                    var attrNames: CFArray?
                    let attrs = (AXUIElementCopyAttributeNames(node.element, &attrNames) == .success ? attrNames as? [String] : nil) ?? []
                    var actionNames: CFArray?
                    let actions = (AXUIElementCopyActionNames(node.element, &actionNames) == .success ? actionNames as? [String] : nil) ?? []
                    let value = axValue(node.element, kAXValueAttribute) as? String
                    let title = axValue(node.element, kAXTitleAttribute) as? String
                    let desc = axValue(node.element, kAXDescriptionAttribute) as? String
                    let help = axValue(node.element, kAXHelpAttribute) as? String
                    let combined = [value, title, desc, help].compactMap { $0 }.joined(separator: " | ")
                    if node.identifier.contains("code-widget") || combined.contains("ax-probe") {
                        hasCodeWidget = true
                    }
                    let indent = String(repeating: "  ", count: min(depth, 8))
                    let preview = combined.replacingOccurrences(of: "\n", with: "\\n").prefix(100)
                    lines.append("\(indent)[\(depth)] \(node.role) id=\(node.identifier.prefix(40)) kids=\(node.children.count) actions=\(actions.prefix(6)) attrs=\(attrs.count) \"\(preview)\"")
                    if !node.children.isEmpty && depth < 12 {
                        for child in node.children.suffix(40).reversed() {
                            stack.append((Node(child), depth + 1))
                        }
                    }
                }
                if hasCodeWidget {
                    log("=== 窗口 \(wIndex) 含代码块的行 row \(rIndex) ===")
                    for line in lines.prefix(40) { log(line) }
                }
            }
        }
    }

    private func updateSubscriptions(_ containers: [AXUIElement]) {
        guard let observer else { return }
        var uniqueContainers: [AXUIElement] = []
        for container in containers where !uniqueContainers.contains(where: { CFEqual($0, container) }) {
            uniqueContainers.append(container)
        }
        for old in watched where !uniqueContainers.contains(where: { CFEqual(old, $0) }) {
            for event in containerNotifications {
                AXObserverRemoveNotification(observer, old, event as CFString)
            }
        }
        for element in uniqueContainers where !watched.contains(where: { CFEqual(element, $0) }) {
            for event in containerNotifications {
                AXObserverAddNotification(observer, element, event as CFString, context)
            }
        }
        watched = uniqueContainers
    }
}

