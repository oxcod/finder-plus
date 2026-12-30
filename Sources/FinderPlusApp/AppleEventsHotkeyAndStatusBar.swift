import Foundation
import AppKit
import Carbon.HIToolbox
import FinderPlusCore
import FinderPlusChrome

// MARK: - NSApplicationDelegate (AppleEvents `'misc'/'mvis'` & `'aevt'/'odoc'`, Activation & Hotkey)

@MainActor
final class FinderPlusAppDelegate: NSObject, NSApplicationDelegate {
    private static func fourCharCode(_ string: StaticString) -> UInt32 {
        precondition(string.utf8CodeUnitCount == 4)
        return string.withUTF8Buffer { buf in
            (UInt32(buf[0]) << 24)
                | (UInt32(buf[1]) << 16)
                | (UInt32(buf[2]) << 8)
                | UInt32(buf[3])
        }
    }

    private static let eventClassMisc: AEEventClass = fourCharCode("misc")
    private static let eventIDMakeVisible: AEEventID = fourCharCode("mvis") // "Show / Reveal in Finder"
    private static let eventIDSelect: AEEventID = fourCharCode("slct")

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        // Register AppleEvent handlers BEFORE first window restoration so cold-launch
        // "Reveal in Finder" (`NSFileViewer = com.finderplus.app`) events are never dropped!
        let aeManager = NSAppleEventManager.shared()
        aeManager.setEventHandler(
            self,
            andSelector: #selector(handleOpenApplicationEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenApplication)
        )
        aeManager.setEventHandler(
            self,
            andSelector: #selector(handleReopenApplicationEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEReopenApplication)
        )
        aeManager.setEventHandler(
            self,
            andSelector: #selector(handleRevealInFinderEvent(_:withReplyEvent:)),
            forEventClass: Self.eventClassMisc,
            andEventID: Self.eventIDMakeVisible
        )
        aeManager.setEventHandler(
            self,
            andSelector: #selector(handleRevealInFinderEvent(_:withReplyEvent:)),
            forEventClass: Self.eventClassMisc,
            andEventID: Self.eventIDSelect
        )
        aeManager.setEventHandler(
            self,
            andSelector: #selector(handleOpenDocumentsEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenDocuments)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = FinderPlusAppController.shared
        let workspace = controller.workspace

        workspace.startIfNeeded()
        syncSystemHelpers(with: workspace.settings)

        workspace.onSettingsChanged = { [weak self] updatedSettings in
            self?.syncSystemHelpers(with: updatedSettings)
        }

        controller.bringMainWindowToFront()
        DispatchQueue.main.async {
            controller.bringMainWindowToFront()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        FinderPlusAppController.shared.handleIncomingURLs(urls, forceReveal: false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        FinderPlusAppController.shared.bringMainWindowToFront()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobalHotKeyManager.shared.unregister()
        MenuBarStatusController.shared.setEnabled(false)
        FinderPlusAppController.shared.workspace.shutdown()
    }

    private func syncSystemHelpers(with settings: AppSettings) {
        if settings.enableGlobalSummonHotkey {
            GlobalHotKeyManager.shared.registerOptionCommandSpace {
                Task { @MainActor in
                    FinderPlusAppController.shared.toggleGlobalSummon()
                }
            }
        } else {
            GlobalHotKeyManager.shared.unregister()
        }

        MenuBarStatusController.shared.setEnabled(settings.enableMenuBarHelper)
        MenuBarStatusController.shared.refreshLanguage(settings.language)
    }

    // MARK: - AppleEvent Handlers

    @objc private func handleOpenApplicationEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        FinderPlusAppController.shared.bringMainWindowToFront()
    }

    @objc private func handleReopenApplicationEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        FinderPlusAppController.shared.bringMainWindowToFront()
    }

    @objc private func handleRevealInFinderEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        let urls = Self.extractURLs(from: event)
        FinderPlusAppController.shared.handleIncomingURLs(urls, forceReveal: true)
    }

    @objc private func handleOpenDocumentsEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        let urls = Self.extractURLs(from: event)
        FinderPlusAppController.shared.handleIncomingURLs(urls, forceReveal: false)
    }

    static func extractURLs(from event: NSAppleEventDescriptor) -> [URL] {
        guard let directObject = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else {
            return []
        }
        var extracted: [URL] = []
        if directObject.descriptorType == DescType(typeAEList) || directObject.numberOfItems > 0 {
            let count = directObject.numberOfItems
            if count > 0 {
                for index in 1...count {
                    if let itemDesc = directObject.atIndex(index),
                       let url = extractSingleURL(from: itemDesc) {
                        extracted.append(url)
                    }
                }
            }
        } else if let single = extractSingleURL(from: directObject) {
            extracted.append(single)
        }
        return extracted
    }

    private static func extractSingleURL(from descriptor: NSAppleEventDescriptor) -> URL? {
        if let directFileURL = descriptor.fileURLValue {
            return directFileURL.standardizedFileURL
        }
        if let coerced = descriptor.coerce(toDescriptorType: DescType(typeFileURL)) {
            if let fileURL = coerced.fileURLValue {
                return fileURL.standardizedFileURL
            }
            let data = coerced.data
            if let str = String(data: data, encoding: .utf8),
               let parsed = URL(string: str),
               parsed.isFileURL {
                return parsed.standardizedFileURL
            }
        }
        if let str = descriptor.stringValue, !str.isEmpty {
            if str.hasPrefix("file://"), let url = URL(string: str) {
                return url.standardizedFileURL
            }
            return URL(fileURLWithPath: (str as NSString).expandingTildeInPath).standardizedFileURL
        }
        return nil
    }
}

// MARK: - Carbon Global Summon Hotkey (`Option+Cmd+Space` — Zero TCC Prompt)

@MainActor
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    // Signature 'FPLS' = 0x46504C53, ID = 1
    fileprivate static let hotKeySignature: OSType = OSType(0x4650_4C53)
    fileprivate static let hotKeyIDValue: UInt32 = 1

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private(set) var lastRegistrationStatus: OSStatus = noErr
    fileprivate var onTrigger: (@Sendable () -> Void)?

    var isRegistered: Bool {
        hotKeyRef != nil
    }

    private init() {}

    @discardableResult
    func registerOptionCommandSpace(action: @escaping @Sendable () -> Void) -> OSStatus {
        onTrigger = action
        guard hotKeyRef == nil else {
            lastRegistrationStatus = noErr
            return noErr
        }

        var installedNewHandler = false
        if eventHandlerRef == nil {
            var eventSpec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )

            let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var incomingID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &incomingID
                )
                if status == noErr
                    && incomingID.signature == OSType(0x4650_4C53)
                    && incomingID.id == 1 {
                    Task { @MainActor in
                        GlobalHotKeyManager.shared.onTrigger?()
                    }
                    return noErr
                }
                return OSStatus(eventNotHandledErr)
            }

            var newHandlerRef: EventHandlerRef?
            let installStatus = InstallEventHandler(
                GetApplicationEventTarget(),
                callback,
                1,
                &eventSpec,
                nil,
                &newHandlerRef
            )
            guard installStatus == noErr, let newHandlerRef else {
                lastRegistrationStatus = installStatus == noErr ? OSStatus(eventInternalErr) : installStatus
                NSLog("[FinderPlus] Failed to install global hotkey Carbon event handler (OSStatus=%d)", Int32(lastRegistrationStatus))
                return lastRegistrationStatus
            }
            eventHandlerRef = newHandlerRef
            installedNewHandler = true
        }

        // Key = Space (kVK_Space = 49), Modifiers = Option + Command
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyIDValue)
        var newHotKeyRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(cmdKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newHotKeyRef
        )

        guard registerStatus == noErr, let newHotKeyRef else {
            hotKeyRef = nil
            if installedNewHandler, let handler = eventHandlerRef {
                RemoveEventHandler(handler)
                eventHandlerRef = nil
            }
            lastRegistrationStatus = registerStatus == noErr ? OSStatus(eventInternalErr) : registerStatus
            NSLog("[FinderPlus] Failed to register Option+Cmd+Space global hotkey (OSStatus=%d)", Int32(lastRegistrationStatus))
            return lastRegistrationStatus
        }

        hotKeyRef = newHotKeyRef
        lastRegistrationStatus = noErr
        return noErr
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        lastRegistrationStatus = noErr
    }
}

// MARK: - Optional `NSStatusItem` Menu Bar Helper (Favorites, Volumes Eject & Emergency Rollback)

@MainActor
final class MenuBarStatusController: NSObject, NSMenuDelegate {
    static let shared = MenuBarStatusController()

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()

    private override init() {
        super.init()
        statusMenu.delegate = self
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                let img = NSImage(
                    systemSymbolName: "folder.badge.gearshape",
                    accessibilityDescription: "FinderPlus"
                )
                img?.isTemplate = true
                button.image = img
                let lang = FinderPlusAppController.shared.workspace.language
                button.toolTip = L10n.tr(
                    lang,
                    zh: "FinderPlus 快捷访问与磁盘管理",
                    en: "FinderPlus Quick Access & Volume Manager"
                )
            }
            item.menu = statusMenu
            statusItem = item
        } else if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    func refreshLanguage(_ language: AppLanguage) {
        let lang = language.resolved
        if let button = statusItem?.button {
            button.toolTip = L10n.tr(
                lang,
                zh: "FinderPlus 快捷访问与磁盘管理",
                en: "FinderPlus Quick Access & Volume Manager"
            )
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let controller = FinderPlusAppController.shared
        let vm = controller.workspace
        let lang = vm.language

        if let button = statusItem?.button {
            button.toolTip = L10n.tr(
                lang,
                zh: "FinderPlus 快捷访问与磁盘管理",
                en: "FinderPlus Quick Access & Volume Manager"
            )
        }

        let statusTitle = vm.finderReplacementStatus.isFullyActive
            ? L10n.tr(lang, zh: "FinderPlus ● 默认文件管理器", en: "FinderPlus ● Default File Viewer")
            : "FinderPlus"
        let headerItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let summonItem = NSMenuItem(
            title: L10n.tr(lang, zh: "打开 FinderPlus", en: "Open FinderPlus"),
            action: #selector(handleShowFinderPlus),
            keyEquivalent: " "
        )
        summonItem.keyEquivalentModifierMask = [.command, .option]
        summonItem.target = self
        menu.addItem(summonItem)

        menu.addItem(.separator())

        // Quick-Open Favorites Submenu
        let favTitle = SidebarSection.favorites.localizedTitle(lang)
        let favParent = NSMenuItem(title: favTitle, action: nil, keyEquivalent: "")
        let favSubmenu = NSMenu(title: favTitle)
        for fav in (SidebarItem.defaultFavorites() + vm.customFavorites) {
            guard let url = fav.url else { continue }
            let item = NSMenuItem(
                title: fav.localizedTitle(lang),
                action: #selector(handleOpenFavoriteURL(_:)),
                keyEquivalent: ""
            )
            item.representedObject = url
            item.target = self
            favSubmenu.addItem(item)
        }
        favParent.submenu = favSubmenu
        menu.addItem(favParent)

        // Saved Workspaces Submenu
        if !vm.savedWorkspaces.isEmpty {
            let wsTitle = L10n.tr(lang, zh: "已保存工作区", en: "Saved Workspaces")
            let wsParent = NSMenuItem(title: wsTitle, action: nil, keyEquivalent: "")
            let wsSubmenu = NSMenu(title: wsTitle)
            for ws in vm.savedWorkspaces {
                let item = NSMenuItem(title: ws.name, action: #selector(handleOpenSavedWorkspace(_:)), keyEquivalent: "")
                item.representedObject = ws.id
                item.target = self
                wsSubmenu.addItem(item)
            }
            wsParent.submenu = wsSubmenu
            menu.addItem(wsParent)
        }

        // Mounted Volumes & 1-Click Safe Eject
        if !vm.volumes.isEmpty {
            menu.addItem(.separator())
            let volHeader = NSMenuItem(
                title: L10n.tr(lang, zh: "已挂载磁盘与宗卷", en: "Mounted Volumes"),
                action: nil,
                keyEquivalent: ""
            )
            volHeader.isEnabled = false
            menu.addItem(volHeader)

            for vol in vm.volumes {
                let freeLabel = L10n.tr(
                    lang,
                    zh: "\(ByteSizeFormatter.format(vol.availableCapacityBytes)) 可用",
                    en: "\(ByteSizeFormatter.format(vol.availableCapacityBytes)) free"
                )
                let openVol = NSMenuItem(
                    title: "\(vol.name) (\(freeLabel))",
                    action: #selector(handleOpenFavoriteURL(_:)),
                    keyEquivalent: ""
                )
                openVol.representedObject = vol.mountPoint
                openVol.target = self
                menu.addItem(openVol)

                if vol.isEjectable || vol.isRemovable {
                    let ejectItem = NSMenuItem(
                        title: L10n.tr(lang, zh: "  ⏏ 弹出移动磁盘: \(vol.name)", en: "  ⏏ Eject \(vol.name)"),
                        action: #selector(handleEjectVolume(_:)),
                        keyEquivalent: ""
                    )
                    ejectItem.representedObject = vol.mountPoint
                    ejectItem.target = self
                    menu.addItem(ejectItem)
                }
            }
        }

        menu.addItem(.separator())

        let toggleLangItem = NSMenuItem(
            title: L10n.tr(lang, zh: "切换语言: 简体中文 / English", en: "Switch Language: 简体中文 / English"),
            action: #selector(handleToggleLanguage),
            keyEquivalent: ""
        )
        toggleLangItem.target = self
        menu.addItem(toggleLangItem)

        let settingsItem = NSMenuItem(
            title: L10n.tr(lang, zh: "设置与系统访达替换…", en: "Settings & Finder Replacement…"),
            action: #selector(handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        // Emergency Atomic Rollback
        let restoreItem = NSMenuItem(
            title: L10n.tr(lang, zh: "紧急回滚：恢复苹果原生访达", en: "Emergency: Restore Apple Finder"),
            action: #selector(handleEmergencyRestoreAppleFinder),
            keyEquivalent: ""
        )
        restoreItem.target = self
        menu.addItem(restoreItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.tr(lang, zh: "退出 FinderPlus", en: "Quit FinderPlus"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)
    }

    @objc private func handleShowFinderPlus() {
        FinderPlusAppController.shared.bringMainWindowToFront()
    }

    @objc private func handleOpenFavoriteURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        FinderPlusAppController.shared.handleIncomingURLs([url], forceReveal: false)
    }

    @objc private func handleOpenSavedWorkspace(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        let vm = FinderPlusAppController.shared.workspace
        if let ws = vm.savedWorkspaces.first(where: { $0.id == id }) {
            vm.activateSavedWorkspace(ws)
            FinderPlusAppController.shared.bringMainWindowToFront()
        }
    }

    @objc private func handleEjectVolume(_ sender: NSMenuItem) {
        guard let mountPoint = sender.representedObject as? URL else { return }
        FinderPlusAppController.shared.workspace.ejectVolume(mountPoint)
    }

    @objc private func handleToggleLanguage() {
        FinderPlusAppController.shared.workspace.toggleLanguage()
    }

    @objc private func handleOpenSettings() {
        let controller = FinderPlusAppController.shared
        controller.bringMainWindowToFront()
        controller.workspace.refreshFinderReplacementStatus()
        controller.workspace.isSettingsPresented = true
    }

    @objc private func handleEmergencyRestoreAppleFinder() {
        FinderPlusAppController.shared.workspace.restoreAppleFinder()
    }
}
