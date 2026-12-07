// DiskGuard — охрана внешних дисков.
// 1. Пока подключён внешний диск (USB/Thunderbolt, не образы симуляторов) —
//    не даёт Mac уснуть по простою (IOPMAssertion PreventUserIdleSystemSleep).
// 2. При выходе из сеанса / перезагрузке / выключении, если внешний диск подключён,
//    останавливает процесс и спрашивает: «Извлечь и продолжить» или «Отмена».
//    Без подтверждения и успешного извлечения сеанс не завершится.
// 3. Значок в строке меню и окно DiskGuard (стиль ZERKALO): подключить диски без переподключения кабеля, извлечь, лог.
// Принудительное засыпание (крышка, меню Apple → Сон) заблокировать нельзя — пишется в лог.

import AppKit
import DiskArbitration
import IOKit.pwr_mgt
import WebKit

// MARK: - Лог

let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/DiskGuard.log")

func log(_ text: String) {
    let formatter = DateFormatter()
    formatter.dateFormat = "dd.MM.yyyy HH:mm:ss"
    let line = "\(formatter.string(from: Date()))  \(text)\n"
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        try? handle.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

// MARK: - diskutil

/// Запускает diskutil и возвращает код и вывод.
@discardableResult
func diskutil(_ arguments: [String]) -> (code: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        return (-1, error.localizedDescription)
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return (process.terminationStatus, output)
}

// MARK: - Внешние диски

/// Подключённый (смонтированный) том внешнего физического диска.
struct ExternalVolume {
    let name: String
    let path: String
    let wholeDisk: String   // например disk6
}

/// Раздел внешнего физического диска (подключённый или нет).
struct ExternalPartition {
    let name: String
    let device: String      // например disk6s1
    let wholeDisk: String
    let mountPoint: String? // nil — не подключён
    let size: Int64
}

func externalVolumes() -> [ExternalVolume] {
    guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
    let urls = FileManager.default.mountedVolumeURLs(
        includingResourceValuesForKeys: [.volumeNameKey],
        options: [.skipHiddenVolumes]) ?? []

    var result: [ExternalVolume] = []
    for url in urls where url.path != "/" {
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let info = DADiskCopyDescription(disk) as? [CFString: Any] else { continue }

        let isInternal = info[kDADiskDescriptionDeviceInternalKey] as? Bool ?? true
        let deviceProtocol = info[kDADiskDescriptionDeviceProtocolKey] as? String ?? ""
        if isInternal || deviceProtocol == "Disk Image" || deviceProtocol == "Virtual Interface" {
            continue
        }

        var wholeName = ""
        if let whole = DADiskCopyWholeDisk(disk), let bsd = DADiskGetBSDName(whole) {
            wholeName = String(cString: bsd)
        }
        let name = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? url.lastPathComponent
        result.append(ExternalVolume(name: name, path: url.path, wholeDisk: wholeName))
    }
    return result
}

/// Все разделы с файловой системой на внешних физических дисках — по `diskutil list -plist external physical`.
func externalPartitions() -> [ExternalPartition] {
    let listing = diskutil(["list", "-plist", "external", "physical"])
    guard listing.code == 0,
          let data = listing.output.data(using: .utf8),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let disks = plist["AllDisksAndPartitions"] as? [[String: Any]] else { return [] }

    var result: [ExternalPartition] = []
    for disk in disks {
        let whole = disk["DeviceIdentifier"] as? String ?? ""
        let partitions = (disk["Partitions"] as? [[String: Any]] ?? []) + (disk["APFSVolumes"] as? [[String: Any]] ?? [])
        for partition in partitions {
            guard let name = partition["VolumeName"] as? String, !name.isEmpty,
                  let device = partition["DeviceIdentifier"] as? String else { continue }
            let content = partition["Content"] as? String ?? ""
            if content == "EFI" || name == "EFI" { continue }
            result.append(ExternalPartition(name: name, device: device, wholeDisk: whole,
                                            mountPoint: partition["MountPoint"] as? String,
                                            size: (partition["Size"] as? NSNumber)?.int64Value ?? 0))
        }
    }
    return result
}

/// Извлекает диски штатно (без force). Возвращает текст ошибки или nil.
func eject(_ wholeDisks: [String], names: [String: String]) -> String? {
    var errors: [String] = []
    for whole in Set(wholeDisks) where !whole.isEmpty {
        let result = diskutil(["eject", whole])
        let name = names[whole] ?? whole
        log("извлечение \(whole) (\(name)): код \(result.code) — \(result.output)")
        if result.code != 0 { errors.append("\(name): \(result.output)") }
    }
    return errors.isEmpty ? nil : errors.joined(separator: "\n")
}

// MARK: - Приложение

final class Guard: NSObject, NSApplicationDelegate, NSMenuDelegate, WKScriptMessageHandler, NSWindowDelegate {
    let testMode = CommandLine.arguments.contains("--test")
    var assertionID: IOPMAssertionID = 0
    var hasAssertion = false
    var isAsking = false
    var busyText: String?          // «Подключаю…» / «Извлекаю…» — показывается в меню
    var statusItem: NSStatusItem!
    var window: NSWindow?
    var webView: WKWebView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        log("запуск\(testMode ? " (тест)" : "")")
        setupStatusItem()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        // Страховка на случай пропущенного уведомления.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.volumesChanged() }
        volumesChanged()
        if CommandLine.arguments.contains("--window") { showWindow() }
    }

    // MARK: Запрет сна

    /// Держит или снимает запрет сна по простою в зависимости от наличия внешних дисков.
    @objc func volumesChanged() {
        let volumes = externalVolumes()
        if !volumes.isEmpty && !hasAssertion {
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "DiskGuard: external disk connected" as CFString,
                                           &assertionID) == kIOReturnSuccess {
                hasAssertion = true
                log("сон по простою запрещён — диски: \(volumes.map(\.name).joined(separator: ", "))")
            }
        } else if volumes.isEmpty && hasAssertion {
            IOPMAssertionRelease(assertionID)
            hasAssertion = false
            log("внешних дисков нет — сон разрешён")
        }
        updateIcon(mounted: !volumes.isEmpty)
        pushState()
    }

    @objc func willSleep() {
        let volumes = externalVolumes()
        if !volumes.isEmpty {
            log("ВНИМАНИЕ: принудительный сон (крышка/меню) с подключённым диском: \(volumes.map(\.name).joined(separator: ", "))")
        }
    }

    // MARK: Строка меню

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon(mounted: false)
    }

    func updateIcon(mounted: Bool) {
        let symbol = mounted ? "externaldrive.fill" : "externaldrive"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DiskGuard")
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.toolTip = mounted ? "DiskGuard: внешний диск подключён, сон по простою запрещён"
                                              : "DiskGuard: внешних дисков нет"
    }

    /// Меню собирается заново при каждом открытии — всегда актуальный список дисков.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let partitions = externalPartitions()

        let openItem = NSMenuItem(title: "Открыть DiskGuard…", action: #selector(showWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        menu.addItem(.separator())

        if let busy = busyText {
            menu.addItem(withTitle: busy, action: nil, keyEquivalent: "")
            menu.addItem(.separator())
        }

        if partitions.isEmpty {
            menu.addItem(withTitle: "Внешних дисков нет", action: nil, keyEquivalent: "")
        }
        for partition in partitions {
            let state = partition.mountPoint == nil ? "не подключён" : "подключён"
            menu.addItem(withTitle: "\(partition.name) — \(state)", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())

        let unmounted = partitions.filter { $0.mountPoint == nil }
        let mounted = partitions.filter { $0.mountPoint != nil }

        let mountItem = NSMenuItem(title: "Подключить внешние диски", action: #selector(mountAll), keyEquivalent: "")
        mountItem.target = self
        mountItem.isEnabled = busyText == nil && !unmounted.isEmpty
        menu.addItem(mountItem)

        for wholeDisk in Set(mounted.map(\.wholeDisk)).sorted() {
            let names = mounted.filter { $0.wholeDisk == wholeDisk }.map(\.name).joined(separator: ", ")
            let item = NSMenuItem(title: "Извлечь «\(names)»", action: #selector(ejectOne(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = wholeDisk
            item.isEnabled = busyText == nil
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let sleepText = hasAssertion ? "Сон по простою: запрещён" : "Сон по простою: разрешён"
        menu.addItem(withTitle: sleepText, action: nil, keyEquivalent: "")
        let logItem = NSMenuItem(title: "Открыть лог", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)
    }

    /// Подключает все неподключённые разделы внешних дисков — без переподключения кабеля.
    @objc func mountAll() {
        mount(Set(externalPartitions().filter { $0.mountPoint == nil }.map(\.wholeDisk)))
    }

    /// Подключает разделы указанных внешних дисков (diskutil mountDisk) в фоне.
    func mount(_ wholeDisks: Set<String>) {
        if wholeDisks.isEmpty { return }
        busyText = "Подключаю… (если идёт проверка диска — это надолго)"
        log("ручное подключение: \(wholeDisks.sorted())")
        pushState()
        DispatchQueue.global().async {
            var errors: [String] = []
            for whole in wholeDisks {
                let result = diskutil(["mountDisk", whole])
                log("подключение \(whole): код \(result.code) — \(result.output)")
                if result.code != 0 { errors.append(result.output) }
            }
            DispatchQueue.main.async {
                self.busyText = nil
                self.volumesChanged()
                if !errors.isEmpty {
                    self.showMessage("Диск не подключился", errors.joined(separator: "\n"))
                }
            }
        }
    }

    @objc func ejectOne(_ sender: NSMenuItem) {
        guard let wholeDisk = sender.representedObject as? String else { return }
        ejectDisk(wholeDisk)
    }

    func ejectDisk(_ wholeDisk: String) {
        let names = Dictionary(externalPartitions().filter { $0.wholeDisk == wholeDisk }
            .map { ($0.wholeDisk, $0.name) }, uniquingKeysWith: { "\($0), \($1)" })
        busyText = "Извлекаю…"
        pushState()
        DispatchQueue.global().async {
            let error = eject([wholeDisk], names: names)
            DispatchQueue.main.async {
                self.busyText = nil
                self.volumesChanged()
                if let error { self.showMessage("Диск не извлечён", "\(error)\n\nЗакройте программы, которые используют диск, и повторите.") }
            }
        }
    }

    @objc func openLog() {
        NSWorkspace.shared.open(logURL)
    }

    func showMessage(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    // MARK: Окно DiskGuard

    @objc func showWindow() {
        if window == nil { buildWindow() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        pushState()
    }

    /// Окно с веб-интерфейсом из Contents/Resources/ui (стиль ZERKALO), тёмный заголовок.
    func buildWindow() {
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "guard")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 640), configuration: config)
        web.setValue(false, forKey: "drawsBackground")

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 640),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "DISKGUARD.v1.0-GRN"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(red: 0.23, green: 0.25, blue: 0.28, alpha: 1)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = web
        win.center()
        win.setFrameAutosaveName("DiskGuard")

        let uiFolder = Bundle.main.resourceURL!.appendingPathComponent("ui")
        web.loadFileURL(uiFolder.appendingPathComponent("index.html"), allowingReadAccessTo: uiFolder)
        window = win
        webView = web
    }

    /// Команды из окна: refresh, mount, mountAll, eject, open, log.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let command = body["cmd"] as? String else { return }
        let disk = body["disk"] as? String ?? ""
        switch command {
        case "mount":    if busyText == nil && !disk.isEmpty { mount([disk]) }
        case "mountAll": if busyText == nil { mountAll() }
        case "eject":    if busyText == nil && !disk.isEmpty { ejectDisk(disk) }
        case "open":     NSWorkspace.shared.open(URL(fileURLWithPath: disk))
        case "log":      openLog()
        default:         pushState()
        }
    }

    /// Отдаёт окну состояние: диски, запрет сна, занятость, хвост лога.
    func pushState() {
        guard let web = webView, window?.isVisible == true else { return }
        let busy = busyText ?? ""
        let locked = hasAssertion
        DispatchQueue.global().async {
            let disks: [[String: Any]] = externalPartitions().map { partition in
                var free: Int64 = 0
                var fileSystem = ""
                if let mount = partition.mountPoint {
                    let values = try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTypeNameKey])
                    free = Int64(values?.volumeAvailableCapacity ?? 0)
                    fileSystem = values?.volumeTypeName ?? ""
                }
                return ["name": partition.name, "device": partition.device, "whole": partition.wholeDisk,
                        "mount": partition.mountPoint ?? "", "size": partition.size, "free": free, "fs": fileSystem]
            }
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            let tail = Array(logText.split(separator: "\n").suffix(80)).map(String.init)
            let state: [String: Any] = ["disks": disks, "sleepLocked": locked, "busy": busy, "log": tail]
            guard let data = try? JSONSerialization.data(withJSONObject: state),
                  let json = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                web.evaluateJavaScript("window.diskguardRender && window.diskguardRender(\(json))")
            }
        }
    }

    // Повторный запуск из Finder/Launchpad — показать окно.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    // MARK: Выход из сеанса / выключение

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isAsking { return .terminateCancel }

        // 'why?' = keyAEQuitReason: система кладёт в атрибут, AppleScript — в параметр.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let candidates = [event?.attributeDescriptor(forKeyword: AEKeyword(0x7768793F)),
                          event?.paramDescriptor(forKeyword: AEKeyword(0x7768793F))]
        let reason = candidates.compactMap { $0 }
            .map { $0.enumCodeValue != 0 ? $0.enumCodeValue : $0.typeCodeValue }
            .first { $0 != 0 } ?? 0
        let codes: [OSType: String] = [
            0x6C6F676F: "выход из сеанса",   // 'logo'
            0x726C676F: "выход из сеанса",   // 'rlgo'
            0x72657374: "перезагрузка",      // 'rest'
            0x73687574: "выключение",        // 'shut'
        ]
        guard let action = codes[reason] else {
            log("завершение без причины сеанса — выхожу")
            return .terminateNow
        }
        let volumes = externalVolumes()
        log("запрос: \(action); внешние диски: \(volumes.map(\.name))")
        if volumes.isEmpty { return .terminateNow }

        isAsking = true
        DispatchQueue.main.async { self.ask(action: action, volumes: volumes) }
        return .terminateLater
    }

    /// Спрашивает подтверждение, извлекает диски и разрешает или отменяет завершение сеанса.
    /// «Отмена» — кнопка по умолчанию (Return/Esc), извлечение — только явным нажатием.
    func ask(action: String, volumes: [ExternalVolume]) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Подключён внешний диск"
        alert.informativeText = "\(volumes.map { "«\($0.name)»" }.joined(separator: ", ")) ещё подключён.\n\nИзвлечь диск и продолжить: \(action)?"
        let cancelButton = alert.addButton(withTitle: "Отмена")
        cancelButton.keyEquivalent = "\r"
        let ejectButton = alert.addButton(withTitle: "Извлечь и продолжить")
        ejectButton.keyEquivalent = ""

        if testMode {
            // В тесте через 3 секунды «нажимается» Отмена — как настоящий клик.
            let timer = Timer(timeInterval: 3, repeats: false) { _ in cancelButton.performClick(nil) }
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
        let answer = alert.runModal()
        log("ответ в окне: \(answer.rawValue == NSApplication.ModalResponse.alertSecondButtonReturn.rawValue ? "Извлечь и продолжить" : "Отмена") (\(answer.rawValue))")

        guard answer == .alertSecondButtonReturn else {
            log("отменено — \(action) остановлен(о)")
            finish(allow: false)
            return
        }
        if testMode {
            log("тест: извлечение пропущено")
            finish(allow: false)
            return
        }
        let names = Dictionary(volumes.map { ($0.wholeDisk, $0.name) }, uniquingKeysWith: { "\($0), \($1)" })
        if let error = eject(volumes.map(\.wholeDisk), names: names) {
            showMessage("Диск не извлечён", "\(error)\n\nЗакройте программы, которые используют диск, и повторите.")
            finish(allow: false)
            return
        }
        log("диски извлечены — продолжаю: \(action)")
        finish(allow: true)
    }

    func finish(allow: Bool) {
        isAsking = false
        NSApp.reply(toApplicationShouldTerminate: allow)
    }
}

if CommandLine.arguments.contains("--list") {
    for volume in externalVolumes() { print("подключён\t\(volume.name)\t\(volume.path)\t\(volume.wholeDisk)") }
    for partition in externalPartitions() { print("раздел\t\(partition.name)\t\(partition.device)\t\(partition.mountPoint ?? "-")") }
    exit(0)
}

let app = NSApplication.shared
let delegate = Guard()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
