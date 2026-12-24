// DiskGuard v1.2 — охрана внешних дисков.
// 1. Пока подключён охраняемый внешний диск (или macOS его проверяет) — Mac не уснёт по простою.
// 2. Выход из сеанса / перезагрузка / выключение — только после подтверждения и успешного извлечения.
// 3. Аварийное отключение (кабель выдернут, диск пропал во сне) — отметка, красный значок,
//    при следующем подключении — предложение проверить файловую систему.
// 4. Диск не извлекается — показывает, какие программы его держат, и может их закрыть.
// 5. ZERKALO: не извлекает диск посреди зеркалирования; «Сделать зеркало и извлечь».
// 6. SMART (если установлен smartctl), свободное место, журнал событий.
// 7. Цветной значок, ⌃⌥⌘E — извлечь все диски, список охраняемых дисков, авто-извлечение при простое,
//    напоминание о крышке при работе от батареи.
// 8. Перед любым сном Mac (крышка, меню, фоновый «сон обслуживания») охраняемые диски штатно отключаются,
//    после пробуждения — подключаются обратно. Диск, вставленный в спящий Mac, больше не теряется во сне.
// 9. Диск вставлен, но macOS сам его не подключил за минуту — DiskGuard подключает его сам.
// 10. Диск с отметкой аварии DiskGuard не даёт подключить сразу и спрашивает: исправить и подключить
//    (diskutil repairVolume) или не подключать. Повреждённый exFAT macOS не подключает даже только для чтения.
// 11. Spotlight на подключённом диске можно выключить (mdutil -i off): индекс — постоянная фоновая запись,
//    при обрыве кабеля чаще всего повреждается именно он.
// Сон при закрытой крышке (и меню Apple → Сон) заблокировать нельзя.

import AppKit
import Carbon
import DiskArbitration
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import UserNotifications
import WebKit

let appVersion = "1.3"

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

/// «12 мин назад», «3 ч назад».
func ago(_ date: Date) -> String {
    let seconds = Int(Date().timeIntervalSince(date))
    if seconds < 90 { return "только что" }
    if seconds < 3600 { return "\(seconds / 60) мин назад" }
    if seconds < 86400 * 2 { return "\(seconds / 3600) ч назад" }
    return "\(seconds / 86400) дн назад"
}

func shortDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "dd.MM HH:mm"
    return formatter.string(from: date)
}

// MARK: - Запуск программ

/// Запускает программу и возвращает код и вывод (stdout + stderr).
@discardableResult
func run(_ path: String, _ arguments: [String]) -> (code: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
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

@discardableResult
func diskutil(_ arguments: [String]) -> (code: Int32, output: String) {
    run("/usr/sbin/diskutil", arguments)
}

// MARK: - Настройки

let supportURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/DiskGuard")

struct Settings: Codable {
    var ignored: [String] = []                // тома без охраны (по имени)
    var idleEjectMinutes = 0                  // авто-извлечение при простое, 0 — выключено
    var lidReminder = true                    // напоминание о крышке при работе от батареи
    var hotkey = true                         // ⌃⌥⌘E — извлечь все диски
    var unclean: [String: Date] = [:]         // том → когда отключился без извлечения
    var mountedSeen: [String: String] = [:]   // охраняемые тома, подключённые при последней проверке → whole disk
    var smartBaseline: [String: [Int]] = [:]  // серийный номер → [переназначенные, ожидающие, неисправимые]
    var unmountOnSleep = true                 // отключать диски перед сном и подключать после пробуждения

    init() {}

    // Отсутствующие ключи (старый файл настроек) — значения по умолчанию.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ignored          = try container.decodeIfPresent([String].self, forKey: .ignored) ?? []
        idleEjectMinutes = try container.decodeIfPresent(Int.self, forKey: .idleEjectMinutes) ?? 0
        lidReminder      = try container.decodeIfPresent(Bool.self, forKey: .lidReminder) ?? true
        hotkey           = try container.decodeIfPresent(Bool.self, forKey: .hotkey) ?? true
        unclean          = try container.decodeIfPresent([String: Date].self, forKey: .unclean) ?? [:]
        mountedSeen      = try container.decodeIfPresent([String: String].self, forKey: .mountedSeen) ?? [:]
        smartBaseline    = try container.decodeIfPresent([String: [Int]].self, forKey: .smartBaseline) ?? [:]
        unmountOnSleep   = try container.decodeIfPresent(Bool.self, forKey: .unmountOnSleep) ?? true
    }

    static var url: URL { supportURL.appendingPathComponent("settings.json") }

    static func load() -> Settings {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return settings
    }

    func save() {
        try? FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) { try? data.write(to: Settings.url, options: .atomic) }
    }

    func isGuarded(_ name: String) -> Bool { !ignored.contains(name) }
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
        log("[ИЗВЛ] извлечение \(whole) (\(name)): код \(result.code) — \(result.output)")
        if result.code != 0 { errors.append("\(name): \(result.output)") }
    }
    return errors.isEmpty ? nil : errors.joined(separator: "\n")
}

/// Том подключён только для чтения.
func isReadOnly(_ mountPoint: String) -> Bool {
    (try? URL(fileURLWithPath: mountPoint).resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
}

/// Индексация Spotlight на томе включена (mdutil -s; «Indexing disabled» — выключена).
func spotlightEnabled(_ mountPoint: String) -> Bool {
    !run("/usr/bin/mdutil", ["-s", mountPoint]).output.contains("Indexing disabled")
}

// MARK: - Штатное отключение (Disk Arbitration)

// Каждое штатное отключение (Finder, diskutil, DiskGuard) система согласует с подписчиками.
// Диск, пропавший без такого согласования, — аварийное отключение.
let approvalLock = NSLock()
var approvals: [String: Date] = [:]   // имя тома или BSD-имя → когда система спросила разрешения
let daQueue = DispatchQueue(label: "ru.diskguard.da")
var daSession: DASession?
var appeared: [String: Date] = [:]    // BSD-имя раздела → когда диск появился (вставлен) при работе DiskGuard
var watchStarted = Date()

func recordApproval(_ disk: DADisk) {
    var keys: [String] = []
    if let info = DADiskCopyDescription(disk) as? [CFString: Any],
       let name = info[kDADiskDescriptionVolumeNameKey] as? String { keys.append(name) }
    if let bsd = DADiskGetBSDName(disk) { keys.append(String(cString: bsd)) }
    if let whole = DADiskCopyWholeDisk(disk), let bsd = DADiskGetBSDName(whole) { keys.append(String(cString: bsd)) }
    approvalLock.lock()
    for key in keys { approvals[key] = Date() }
    approvalLock.unlock()
}

// Подключение после аварии: macOS перед подключением проверяет диск (на большом exFAT — часами).
// DiskGuard придерживает такое подключение и спрашивает, а подключает уже сам, по выбору.
var mountAllowed: [String: Date] = [:]   // BSD-имя раздела → до какого времени подключение идёт без вопроса

/// Разрешить подключение разделов без вопроса (DiskGuard подключает их сам) на две минуты.
func allowMount(_ devices: [String]) {
    approvalLock.lock()
    for device in devices { mountAllowed[device] = Date().addingTimeInterval(120) }
    approvalLock.unlock()
}

/// Согласование подключения: охраняемый внешний том с отметкой аварии — придержать и спросить.
func mountDissent(_ disk: DADisk) -> Unmanaged<DADissenter>? {
    guard let bsdName = DADiskGetBSDName(disk),
          let info = DADiskCopyDescription(disk) as? [CFString: Any],
          let name = info[kDADiskDescriptionVolumeNameKey] as? String,
          info[kDADiskDescriptionDeviceInternalKey] as? Bool == false else { return nil }
    let deviceProtocol = info[kDADiskDescriptionDeviceProtocolKey] as? String ?? ""
    if deviceProtocol == "Disk Image" || deviceProtocol == "Virtual Interface" { return nil }

    let settings = Settings.load()
    guard settings.unclean[name] != nil, settings.isGuarded(name) else { return nil }
    let device = String(cString: bsdName)
    approvalLock.lock()
    let allowed = mountAllowed[device].map { $0 > Date() } ?? false
    approvalLock.unlock()
    if allowed { return nil }

    log("[АВАРИЯ] «\(name)» (\(device)): подключение придержано — спрашиваю, проверять ли диск")
    DispatchQueue.main.async { guardInstance?.askMountUnclean(name: name, device: device) }
    let reason = "DiskGuard: диск отключился без извлечения, выберите, проверять ли его" as CFString
    return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(kDAReturnNotPermitted), reason))
}

func approvedRecently(_ keys: [String]) -> Bool {
    approvalLock.lock()
    defer { approvalLock.unlock() }
    return keys.contains { key in approvals[key].map { Date().timeIntervalSince($0) < 300 } ?? false }
}

/// Подписка на согласование отключений и появление дисков. Ответ — сразу «можно»: DiskGuard ничего не задерживает.
func startDiskWatch() {
    guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
    DARegisterDiskUnmountApprovalCallback(session, nil, { disk, _ in
        recordApproval(disk)
        return nil
    }, nil)
    DARegisterDiskEjectApprovalCallback(session, nil, { disk, _ in
        recordApproval(disk)
        return nil
    }, nil)
    DARegisterDiskMountApprovalCallback(session, nil, { disk, _ in
        mountDissent(disk)
    }, nil)
    DARegisterDiskAppearedCallback(session, nil, { disk, _ in
        // Сразу после подписки система перечисляет уже вставленные диски — это не «появление».
        if Date().timeIntervalSince(watchStarted) > 5, let bsd = DADiskGetBSDName(disk) {
            approvalLock.lock()
            appeared[String(cString: bsd)] = Date()
            approvalLock.unlock()
        }
        DispatchQueue.main.async { guardInstance?.scheduleRefresh() }
    }, nil)
    watchStarted = Date()
    DASessionSetDispatchQueue(session, daQueue)
    daSession = session
}

// MARK: - Сон системы (IOKit)

// Сообщения IOKit о сне (iokit_common_msg — макросы, в Swift недоступны).
let messageCanSystemSleep: UInt32 = 0xE000_0270
let messageSystemWillSleep: UInt32 = 0xE000_0280
var powerRootPort: io_connect_t = 0
var powerNotifier: io_object_t = 0

/// Подписка на сон системы. В отличие от NSWorkspace.willSleepNotification, сюда приходит и сон
/// из фонового пробуждения (DarkWake → «Maintenance Sleep»), когда экран так и не включался.
func startSleepWatch() {
    var port: IONotificationPortRef?
    powerRootPort = IORegisterForSystemPower(nil, &port, { _, _, messageType, messageArgument in
        let notificationID = Int(bitPattern: messageArgument)
        switch messageType {
        case messageCanSystemSleep:
            IOAllowPowerChange(powerRootPort, notificationID)
        case messageSystemWillSleep:
            guard let instance = guardInstance else {
                IOAllowPowerChange(powerRootPort, notificationID)
                return
            }
            instance.unmountBeforeSleep { IOAllowPowerChange(powerRootPort, notificationID) }
        default:
            break
        }
    }, &powerNotifier)
    guard powerRootPort != 0, let port else {
        log("[СОН] не удалось подписаться на сон системы — диски перед сном отключаться не будут")
        return
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
}

// MARK: - Системная проверка диска (fsck)

/// Идущие проверки fsck на разделах: устройство (disk6s1) → сколько уже идёт («12:34»).
func runningSystemChecks() -> [String: String] {
    let result = run("/bin/ps", ["-axo", "etime=,command="])
    var checks: [String: String] = [:]
    for line in result.output.split(separator: "\n") where line.contains("fsck") {
        let text = String(line).trimmingCharacters(in: .whitespaces)
        guard let range = text.range(of: "disk[0-9]+s[0-9]+", options: .regularExpression) else { continue }
        let elapsed = text.split(separator: " ").first.map(String.init) ?? ""
        checks[String(text[range])] = elapsed
    }
    return checks
}

// MARK: - Кто держит диск

struct Holder {
    let pid: Int32
    let name: String
    let app: NSRunningApplication?
}

/// Процессы с открытыми файлами на томах (lsof по точке подключения — все файлы этой файловой системы).
func holders(_ mounts: [String]) -> [Holder] {
    var found: [Int32: String] = [:]
    for mount in mounts {
        var pid: Int32 = 0
        for line in run("/usr/sbin/lsof", ["-Fpc", mount]).output.split(separator: "\n") {
            if line.hasPrefix("p") { pid = Int32(line.dropFirst()) ?? 0 }
            if line.hasPrefix("c"), pid > 0, pid != getpid() { found[pid] = String(line.dropFirst()) }
        }
    }
    return found.sorted { $0.key < $1.key }.map { pid, name in
        let app = NSRunningApplication(processIdentifier: pid)
        let isRegular = app?.activationPolicy == .regular && app?.bundleIdentifier != "com.apple.finder"
        return Holder(pid: pid, name: app?.localizedName ?? name, app: isRegular ? app : nil)
    }
}

// MARK: - ZERKALO

struct ZMirror {
    let id: String
    let name: String
    let dst: String
    let enabled: Bool
}

let zerkaloDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/ZERKALO")
let zerkaloBinary = "/Applications/ZERKALO.app/Contents/MacOS/ZERKALO"

/// Зеркала ZERKALO, чья папка назначения лежит на одном из томов.
func zerkaloMirrors(on mounts: [String]) -> [ZMirror] {
    guard let data = try? Data(contentsOf: zerkaloDir.appendingPathComponent("config.json")),
          let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let mirrors = config["mirrors"] as? [[String: Any]] else { return [] }
    return mirrors.compactMap { mirror in
        guard let id = mirror["id"] as? String, let dst = mirror["dst"] as? String,
              mounts.contains(where: { dst == $0 || dst.hasPrefix($0 + "/") }) else { return nil }
        return ZMirror(id: id, name: mirror["name"] as? String ?? id, dst: dst, enabled: mirror["enabled"] as? Bool ?? true)
    }
}

/// Идёт ли сейчас прогон зеркала: живая блокировка .zerkalo.lock в папке назначения.
func zerkaloRunning(_ mirror: ZMirror) -> Bool {
    let lockPath = (mirror.dst as NSString).appendingPathComponent(".zerkalo.lock")
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: lockPath) else { return false }
    if let modified = attributes[.modificationDate] as? Date, Date().timeIntervalSince(modified) > 6 * 3600 { return false }
    let text = (try? String(contentsOfFile: lockPath, encoding: .utf8)) ?? ""
    let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    if pid <= 0 { return true }
    return kill(pid, 0) == 0 || errno == EPERM
}

/// Когда зеркало в последний раз успешно скопировано (state/<id>.json, lastOk).
func zerkaloLastOK(_ mirror: ZMirror) -> Date? {
    guard let data = try? Data(contentsOf: zerkaloDir.appendingPathComponent("state/\(mirror.id).json")),
          let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          var text = state["lastOk"] as? String else { return nil }
    // Go пишет наносекунды — дробную часть отбрасываем.
    if let fraction = text.range(of: "\\.[0-9]+", options: .regularExpression) { text.removeSubrange(fraction) }
    guard let date = ISO8601DateFormatter().date(from: text), date.timeIntervalSince1970 > 946_684_800 else { return nil }
    return date
}

// MARK: - SMART

let smartctlPath = ["/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl", "/opt/homebrew/sbin/smartctl", "/usr/local/sbin/smartctl"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

struct SmartInfo {
    var text: String
    var level: String   // good / warn / bad / na
    var date: Date
    var serial: String?
    var counters: [Int]?
}

/// Читает SMART внешнего диска через smartctl (сначала как есть, потом через SAT — так работают USB-переходники).
func readSmart(_ wholeDisk: String) -> SmartInfo {
    guard let smartctl = smartctlPath else {
        return SmartInfo(text: "нет smartctl — brew install smartmontools", level: "na", date: Date())
    }
    var json: [String: Any] = [:]
    for arguments in [["-j", "-a", "/dev/\(wholeDisk)"], ["-j", "-a", "-d", "sat", "/dev/\(wholeDisk)"]] {
        let result = run(smartctl, arguments)
        json = (result.output.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        if json["smart_status"] != nil { break }
    }
    guard let status = json["smart_status"] as? [String: Any] else {
        return SmartInfo(text: "недоступно (USB-переходник не передаёт SMART)", level: "na", date: Date())
    }

    let passed = status["passed"] as? Bool ?? true
    let temperature = (json["temperature"] as? [String: Any])?["current"] as? Int
    let hours = (json["power_on_time"] as? [String: Any])?["hours"] as? Int
    var raw: [Int: Int] = [:]
    let table = (json["ata_smart_attributes"] as? [String: Any])?["table"] as? [[String: Any]] ?? []
    for attribute in table {
        if let id = attribute["id"] as? Int, let value = (attribute["raw"] as? [String: Any])?["value"] as? Int { raw[id] = value }
    }
    let counters = [raw[5] ?? 0, raw[197] ?? 0, raw[198] ?? 0]

    var parts = [passed ? "ОК" : "НЕИСПРАВЕН"]
    if let temperature { parts.append("\(temperature)°C") }
    if let hours { parts.append("\(hours) ч") }
    if !table.isEmpty { parts.append("перен. \(counters[0]) · ожид. \(counters[1]) · ошиб. \(counters[2])") }
    let level = !passed ? "bad" : (counters.contains { $0 > 0 } ? "warn" : "good")
    return SmartInfo(text: parts.joined(separator: " · "), level: level, date: Date(),
                     serial: json["serial_number"] as? String, counters: table.isEmpty ? nil : counters)
}

// MARK: - Активность диска (для авто-извлечения)

/// Сколько байт прочитано и записано диском с момента подключения (статистика IOBlockStorageDriver).
func diskIOBytes(_ wholeDisk: String) -> UInt64? {
    guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, wholeDisk) else { return nil }
    var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard entry != 0 else { return nil }
    for _ in 0..<8 {
        var parent: io_registry_entry_t = 0
        let status = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
        IOObjectRelease(entry)
        guard status == KERN_SUCCESS else { return nil }
        entry = parent
        if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
            defer { IOObjectRelease(entry) }
            guard let stats = IORegistryEntryCreateCFProperty(entry, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { return nil }
            let read = (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            let written = (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            return read &+ written
        }
    }
    IOObjectRelease(entry)
    return nil
}

// MARK: - Питание

func onBattery() -> Bool {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    return type == kIOPMBatteryPowerKey
}

// MARK: - Уведомления

func notify(_ title: String, _ body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
}

// MARK: - Приложение

weak var guardInstance: Guard?

final class Guard: NSObject, NSApplicationDelegate, NSMenuDelegate, WKScriptMessageHandler, NSWindowDelegate,
                   UNUserNotificationCenterDelegate {
    let testMode = CommandLine.arguments.contains("--test")
    var settings = Settings.load()
    var assertionID: IOPMAssertionID = 0
    var hasAssertion = false
    var isAsking = false
    var busyText: String?              // «Подключаю…» / «Извлекаю…» / «Проверяю…» — в меню и окне
    var busySince = Date()
    var verifying = false              // идёт проверка DiskGuard — сон запрещён
    var statusItem: NSStatusItem!
    var window: NSWindow?
    var webView: WKWebView?
    var lastPushed = ""                // что окно уже показывает — одинаковое состояние не перерисовывается

    var guardedMounted: [String: String] = [:]   // охраняемые подключённые тома → whole disk
    var systemChecks: [String: String] = [:]     // идущие fsck на внешних разделах: устройство → время
    var checkSeen: Set<String> = []              // тома, которые macOS проверял при этом подключении
    var askedUnclean: Set<String> = []           // уже предлагали проверку при этом подключении
    var lowSpaceWarned: Set<String> = []
    var batteryReminded = false
    var zerkaloActive = false
    var smartCache: [String: SmartInfo] = [:]    // whole disk → SMART
    var smartInFlight: Set<String> = []
    var ioActivity: [String: (bytes: UInt64, since: Date)] = [:]
    var refreshPending = false
    var hotKeyRef: EventHotKeyRef?
    var powerSource: CFRunLoopSource?
    var autoMountTried: Set<String> = []         // разделы, которые DiskGuard уже пробовал подключить сам
    var sleepUnmounted: Set<String> = []         // whole disks, отключённые перед сном, — подключить после пробуждения
    var askingMount: Set<String> = []            // разделы, по которым сейчас открыт вопрос о проверке

    func applicationDidFinishLaunching(_ notification: Notification) {
        log("запуск v\(appVersion)\(testMode ? " (тест)" : "")")
        guardInstance = self
        guardedMounted = settings.mountedSeen
        setupStatusItem()

        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        startDiskWatch()
        startPowerWatch()
        startSleepWatch()
        installHotKeyHandler()
        applyHotKey()

        // Страховка на случай пропущенного уведомления + авто-извлечение при простое.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.volumesChanged()
            self?.checkIdle()
        }
        volumesChanged()
        if CommandLine.arguments.contains("--window") { showWindow() }
    }

    /// Несколько событий подряд (появление дисков) — одно обновление.
    func scheduleRefresh() {
        if refreshPending { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.refreshPending = false
            self.volumesChanged()
        }
    }

    func setBusy(_ text: String?) {
        if text != nil && busyText == nil { busySince = Date() }
        busyText = text
        updateIcon()
        pushState()
    }

    // MARK: Состояние дисков

    /// Главная проверка: запрет сна, аварийные отключения, системная проверка, место, SMART, значок.
    @objc func volumesChanged() {
        let volumes = externalVolumes().filter { settings.isGuarded($0.name) }
        let now = Dictionary(volumes.map { ($0.name, $0.wholeDisk) }, uniquingKeysWith: { first, _ in first })
        let partitions = externalPartitions()
        systemChecks = runningSystemChecks().filter { device, _ in partitions.contains { $0.device == device } }

        detectGone(previous: guardedMounted, now: now)
        noteSystemChecks(partitions)
        for (name, _) in now where guardedMounted[name] == nil { volumeAppeared(name) }
        for name in askedUnclean where now[name] == nil { askedUnclean.remove(name) }
        guardedMounted = now
        if settings.mountedSeen != now {
            settings.mountedSeen = now
            settings.save()
        }

        autoMountStuck(partitions)
        updateAssertion(volumes)
        checkFreeSpace(volumes)
        checkBatteryReminder()
        refreshSmart(Set(now.values))
        zerkaloActive = zerkaloMirrors(on: volumes.map(\.path)).contains(where: zerkaloRunning)
        updateIcon()
        pushState()
    }

    /// Диск вставлен больше минуты назад, macOS его не подключил и не проверяет — подключить самим.
    /// Один раз на каждое появление диска: отключённый вручную (Дисковая утилита) не трогаем.
    func autoMountStuck(_ partitions: [ExternalPartition]) {
        approvalLock.lock()
        let seen = appeared
        approvalLock.unlock()
        let stuck = partitions.filter { partition in
            guard partition.mountPoint == nil, settings.isGuarded(partition.name),
                  systemChecks[partition.device] == nil, !autoMountTried.contains(partition.device),
                  let since = seen[partition.device] else { return false }
            let waited = Date().timeIntervalSince(since)
            return waited > 60 && waited < 3600
        }
        guard !stuck.isEmpty, busyText == nil else { return }
        for partition in stuck {
            autoMountTried.insert(partition.device)
            log("[ПОДКЛ] «\(partition.name)» вставлен, но macOS не подключил его за минуту — подключаю сам")
        }
        mount(Set(stuck.map(\.wholeDisk)))
    }

    /// Тома, пропавшие без согласования с системой, — аварийное отключение.
    func detectGone(previous: [String: String], now: [String: String]) {
        for (name, whole) in previous where now[name] == nil && settings.isGuarded(name) {
            if approvedRecently([name, whole]) {
                log("[ИЗВЛ] «\(name)» отключён штатно")
                continue
            }
            settings.unclean[name] = Date()
            settings.save()
            log("[АВАРИЯ] «\(name)» отключился без извлечения (кабель, сон или сбой питания)")
            notify("Диск «\(name)» отключился без извлечения",
                   "При следующем подключении DiskGuard предложит проверить его.")
        }
    }

    /// macOS сам проверяет диск после аварии (fsck) — запоминаем, чтобы не предлагать проверку повторно.
    func noteSystemChecks(_ partitions: [ExternalPartition]) {
        for (device, elapsed) in systemChecks {
            guard let name = partitions.first(where: { $0.device == device })?.name, !checkSeen.contains(name) else { continue }
            checkSeen.insert(name)
            log("[ПРОВЕРКА] macOS проверяет «\(name)» (идёт \(elapsed)) — не отключайте диск")
            notify("macOS проверяет «\(name)»", "Это может занять до получаса. Не отключайте диск — Mac не уснёт до конца проверки.")
        }
    }

    /// Новый подключённый том: если в прошлый раз он отключился аварийно — проверка.
    func volumeAppeared(_ name: String) {
        log("[ПОДКЛ] «\(name)» подключён")
        guard let when = settings.unclean[name] else { return }
        if checkSeen.contains(name) {
            settings.unclean[name] = nil
            settings.save()
            log("[ПРОВЕРКА] macOS проверил «\(name)» при подключении — отметка аварии снята")
            notify("Диск «\(name)» подключён", "macOS проверил его после аварийного отключения.")
            return
        }
        guard !askedUnclean.contains(name) else { return }
        askedUnclean.insert(name)
        DispatchQueue.main.async { self.offerCheck(name, since: when) }
    }

    func updateAssertion(_ volumes: [ExternalVolume]) {
        let keepAwake = !volumes.isEmpty || !systemChecks.isEmpty || verifying
        if keepAwake && !hasAssertion {
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "DiskGuard: external disk connected" as CFString,
                                           &assertionID) == kIOReturnSuccess {
                hasAssertion = true
                let reason = volumes.isEmpty ? "идёт проверка диска" : "диски: \(volumes.map(\.name).joined(separator: ", "))"
                log("сон по простою запрещён — \(reason)")
            }
        } else if !keepAwake && hasAssertion {
            IOPMAssertionRelease(assertionID)
            hasAssertion = false
            log("внешних дисков нет — сон разрешён")
        }
    }

    /// Предупреждение, когда свободно меньше 10% (повтор — после того как станет больше 12%).
    func checkFreeSpace(_ volumes: [ExternalVolume]) {
        for volume in volumes {
            let values = try? URL(fileURLWithPath: volume.path).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
            guard let free = values?.volumeAvailableCapacity, let total = values?.volumeTotalCapacity, total > 0 else { continue }
            let share = Double(free) / Double(total)
            if share < 0.10 && !lowSpaceWarned.contains(volume.name) {
                lowSpaceWarned.insert(volume.name)
                let freeText = ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file)
                log("[МЕСТО] на «\(volume.name)» свободно \(freeText) (\(Int(share * 100))%)")
                notify("Мало места на «\(volume.name)»", "Свободно \(freeText) — меньше 10%.")
            } else if share > 0.12 {
                lowSpaceWarned.remove(volume.name)
            }
        }
    }

    // MARK: Сон, крышка, батарея

    func startPowerWatch() {
        guard let source = IOPSNotificationCreateRunLoopSource({ _ in
            DispatchQueue.main.async { guardInstance?.checkBatteryReminder() }
        }, nil)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        powerSource = source
    }

    /// Mac на батарее и диск подключён — один раз напомнить извлечь диск перед закрытием крышки.
    func checkBatteryReminder() {
        if guardedMounted.isEmpty || !onBattery() {
            batteryReminded = false
            return
        }
        guard settings.lidReminder, !batteryReminded else { return }
        batteryReminded = true
        let names = guardedMounted.keys.sorted().map { "«\($0)»" }.joined(separator: ", ")
        log("[КРЫШКА] Mac на батарее, подключён \(names) — напоминание")
        notify("Mac работает от батареи", "\(names) подключён. Перед тем как закрыть крышку, извлеките диск: ⌃⌥⌘E или меню DiskGuard.")
    }

    @objc func willSleep() {
        if !guardedMounted.isEmpty && !settings.unmountOnSleep {
            log("[СОН] ВНИМАНИЕ: принудительный сон (крышка/меню) с подключённым диском: \(guardedMounted.keys.sorted().joined(separator: ", "))")
        }
    }

    /// Перед сном системы — штатно отключить охраняемые диски (без извлечения: устройство остаётся,
    /// после пробуждения его можно подключить обратно). `done` разрешает сон; система ждёт его до 30 с.
    func unmountBeforeSleep(_ done: @escaping () -> Void) {
        let volumes = guardedMounted
        guard settings.unmountOnSleep, !volumes.isEmpty else {
            done()
            return
        }
        let names = volumes.keys.sorted().joined(separator: ", ")
        if testMode {
            log("[СОН] тест: перед сном отключил бы \(names)")
            done()
            return
        }
        log("[СОН] Mac засыпает — отключаю \(names)")
        DispatchQueue.global().async {
            var unmounted: Set<String> = []
            var failed: [String] = []
            for whole in Set(volumes.values) where !whole.isEmpty {
                let result = diskutil(["unmountDisk", whole])
                log("[СОН] отключение \(whole): код \(result.code) — \(result.output)")
                if result.code == 0 { unmounted.insert(whole) } else { failed.append(whole) }
            }
            DispatchQueue.main.async {
                // Состояние — до сна: иначе после долгого сна пропажа дисков выглядела бы аварией.
                self.sleepUnmounted.formUnion(unmounted)
                for (name, whole) in volumes where unmounted.contains(whole) {
                    self.guardedMounted[name] = nil
                    log("[ИЗВЛ] «\(name)» отключён штатно перед сном")
                }
                self.settings.mountedSeen = self.guardedMounted
                self.settings.save()
                if !failed.isEmpty {
                    let held = volumes.filter { failed.contains($0.value) }.keys.sorted().joined(separator: ", ")
                    log("[СОН] ВНИМАНИЕ: не удалось отключить \(held) — диск занят, засыпаю с подключённым диском")
                }
                done()
            }
        }
    }

    @objc func didWake() {
        let before = guardedMounted
        // USB-диски после сна появляются не сразу.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            self.volumesChanged()
            self.remountAfterSleep()
            guard !before.isEmpty else { return }
            let lost = before.keys.filter { self.guardedMounted[$0] == nil }
            log(lost.isEmpty ? "[СОН] пробуждение: диски на месте" : "[СОН] пробуждение: пропали \(lost.sorted().joined(separator: ", "))")
        }
    }

    /// Диски, отключённые перед сном и всё ещё вставленные, — подключить обратно.
    func remountAfterSleep() {
        guard !sleepUnmounted.isEmpty else { return }
        let waiting = sleepUnmounted
        sleepUnmounted = []
        let present = Set(externalPartitions().filter { $0.mountPoint == nil && waiting.contains($0.wholeDisk) }.map(\.wholeDisk))
        let missing = waiting.subtracting(present).subtracting(Set(guardedMounted.values))
        if !missing.isEmpty { log("[СОН] после пробуждения нет дисков \(missing.sorted()) — вынуты во сне, это безопасно") }
        if present.isEmpty { return }
        log("[СОН] пробуждение: подключаю обратно \(present.sorted())")
        mount(present)
    }

    // MARK: Строка меню

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
    }

    /// Красный — была авария, жёлтый — идёт работа (проверка, извлечение, зеркало), зелёный — диск под охраной.
    func updateIcon() {
        let unclean = !settings.unclean.isEmpty
        let working = busyText != nil || !systemChecks.isEmpty || zerkaloActive
        let mounted = !guardedMounted.isEmpty
        let symbol = mounted ? "externaldrive.fill" : (unclean ? "externaldrive.badge.exclamationmark" : "externaldrive")
        var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DiskGuard")
            ?? NSImage(systemSymbolName: "externaldrive", accessibilityDescription: "DiskGuard")
        let color: NSColor? = unclean ? .systemRed : (working ? .systemYellow : (mounted ? .systemGreen : nil))
        if let color, let colored = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) {
            image = colored
            image?.isTemplate = false
        } else {
            image?.isTemplate = true
        }
        statusItem?.button?.image = image

        var tip = mounted ? "DiskGuard: диск под охраной, сон по простою запрещён" : "DiskGuard: внешних дисков нет"
        if working { tip = "DiskGuard: \(busyText ?? (systemChecks.isEmpty ? "идёт зеркалирование ZERKALO" : "macOS проверяет диск"))" }
        if unclean { tip += "\nАварийное отключение: \(settings.unclean.keys.sorted().joined(separator: ", "))" }
        statusItem?.button?.toolTip = tip
    }

    func menuItem(_ title: String, _ action: Selector?, object: Any? = nil, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = object
        item.isEnabled = enabled && action != nil
        return item
    }

    /// Меню собирается заново при каждом открытии — всегда актуальный список дисков.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let partitions = externalPartitions()
        let idle = busyText == nil

        menu.addItem(menuItem("Открыть DiskGuard…", #selector(showWindow)))
        menu.addItem(.separator())

        if let busy = busyText {
            menu.addItem(withTitle: busy, action: nil, keyEquivalent: "")
            menu.addItem(.separator())
        }

        if partitions.isEmpty {
            menu.addItem(withTitle: "Внешних дисков нет", action: nil, keyEquivalent: "")
        }
        for partition in partitions {
            var state = partition.mountPoint == nil ? "не подключён" : "подключён"
            if let mountPoint = partition.mountPoint, isReadOnly(mountPoint) { state += " (только чтение)" }
            if systemChecks[partition.device] != nil { state = "macOS проверяет (\(systemChecks[partition.device]!))" }
            if !settings.isGuarded(partition.name) { state += ", без охраны" }
            menu.addItem(withTitle: "\(partition.name) — \(state)", action: nil, keyEquivalent: "")
        }
        for name in settings.unclean.keys.sorted() where !partitions.contains(where: { $0.name == name }) {
            menu.addItem(withTitle: "⚠ \(name) — отключился без извлечения", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())

        let unmounted = partitions.filter { $0.mountPoint == nil }
        let mounted = partitions.filter { $0.mountPoint != nil }
        menu.addItem(menuItem("Подключить внешние диски", #selector(mountAll), enabled: idle && !unmounted.isEmpty))

        for wholeDisk in Set(mounted.map(\.wholeDisk)).sorted() {
            let diskParts = mounted.filter { $0.wholeDisk == wholeDisk }
            let names = diskParts.map(\.name).joined(separator: ", ")
            menu.addItem(menuItem("Извлечь «\(names)»", #selector(ejectOne(_:)), object: wholeDisk, enabled: idle))
            if !zerkaloMirrors(on: diskParts.compactMap(\.mountPoint)).isEmpty,
               FileManager.default.isExecutableFile(atPath: zerkaloBinary) {
                menu.addItem(menuItem("Сделать зеркало и извлечь «\(names)»", #selector(mirrorEjectOne(_:)), object: wholeDisk, enabled: idle))
            }
        }
        if !mounted.isEmpty {
            let all = menuItem("Извлечь все диски", #selector(ejectAll), enabled: idle)
            if settings.hotkey {
                all.keyEquivalent = "e"
                all.keyEquivalentModifierMask = [.control, .option, .command]
            }
            menu.addItem(all)
        }
        for partition in mounted where settings.unclean[partition.name] != nil {
            menu.addItem(menuItem("Проверить «\(partition.name)»", #selector(verifyOne(_:)), object: partition.device, enabled: idle))
        }
        for partition in mounted {
            guard let mount = partition.mountPoint else { continue }
            let title = spotlightEnabled(mount) ? "Выключить Spotlight на «\(partition.name)»" : "Включить Spotlight на «\(partition.name)»"
            menu.addItem(menuItem(title, #selector(spotlightOne(_:)), object: mount))
        }
        if !settings.unclean.isEmpty {
            menu.addItem(menuItem("Снять отметку аварии", #selector(clearAllUnclean)))
        }

        menu.addItem(.separator())
        menu.addItem(withTitle: hasAssertion ? "Сон по простою: запрещён" : "Сон по простою: разрешён", action: nil, keyEquivalent: "")
        menu.addItem(menuItem("Открыть лог", #selector(openLog)))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(menuItem("Завершить DiskGuard", #selector(quitApp)))
    }

    // MARK: Подключение

    /// Подключает все неподключённые разделы внешних дисков — без переподключения кабеля.
    @objc func mountAll() {
        mount(Set(externalPartitions().filter { $0.mountPoint == nil }.map(\.wholeDisk)))
    }

    /// Подключает разделы указанных внешних дисков (diskutil mountDisk) в фоне.
    func mount(_ requested: Set<String>) {
        // Разделы с отметкой аварии — сначала вопрос, подключение — по выбору.
        let unclean = externalPartitions().filter { partition in
            requested.contains(partition.wholeDisk) && partition.mountPoint == nil
                && settings.unclean[partition.name] != nil && settings.isGuarded(partition.name)
        }
        for partition in unclean { askMountUnclean(name: partition.name, device: partition.device) }
        let wholeDisks = requested.subtracting(unclean.map(\.wholeDisk))
        if wholeDisks.isEmpty { return }
        setBusy("Подключаю… (если идёт проверка диска — это надолго)")
        log("[ПОДКЛ] ручное подключение: \(wholeDisks.sorted())")
        DispatchQueue.global().async {
            var errors: [String] = []
            for whole in wholeDisks {
                let result = diskutil(["mountDisk", whole])
                log("[ПОДКЛ] подключение \(whole): код \(result.code) — \(result.output)")
                if result.code != 0 { errors.append(result.output) }
            }
            DispatchQueue.main.async {
                self.setBusy(nil)
                self.volumesChanged()
                if !errors.isEmpty {
                    self.showMessage("Диск не подключился", errors.joined(separator: "\n"))
                }
            }
        }
    }

    // MARK: Извлечение

    @objc func ejectOne(_ sender: NSMenuItem) {
        guard let wholeDisk = sender.representedObject as? String else { return }
        requestEject([wholeDisk])
    }

    /// Извлечь все внешние диски (меню, окно, ⌃⌥⌘E).
    @objc func ejectAll() {
        let wholes = Array(Set(externalVolumes().map(\.wholeDisk)))
        if wholes.isEmpty {
            notify("DiskGuard", "Подключённых внешних дисков нет.")
            return
        }
        requestEject(wholes) { ok in
            if ok { notify("Диски извлечены", "Можно отключать кабель и закрывать крышку.") }
        }
    }

    /// Извлечение по команде пользователя: если идёт зеркалирование — спросить, дождаться ли его.
    func requestEject(_ wholeDisks: [String], completion: ((Bool) -> Void)? = nil) {
        guard busyText == nil else { return }
        let mounts = externalPartitions().filter { wholeDisks.contains($0.wholeDisk) }.compactMap(\.mountPoint)
        let active = zerkaloMirrors(on: mounts).filter(zerkaloRunning)
        if !active.isEmpty {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Идёт зеркалирование ZERKALO"
            alert.informativeText = "Сейчас копируется \(active.map { "«\($0.name)»" }.joined(separator: ", ")). Извлечь диск, когда копирование закончится?"
            alert.addButton(withTitle: "Дождаться и извлечь")
            alert.addButton(withTitle: "Отмена")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        performEject(wholeDisks, interactive: true) { ok in completion?(ok) }
    }

    /// Извлекает диски: ждёт окончания зеркала ZERKALO, при неудаче показывает, кто держит диск.
    /// interactive = false (авто-извлечение) — без окон, только лог.
    func performEject(_ wholeDisks: [String], interactive: Bool, attempt: Int = 1, completion: @escaping (Bool) -> Void) {
        let wholes = Array(Set(wholeDisks)).sorted()
        let parts = externalPartitions().filter { wholes.contains($0.wholeDisk) }
        let mounts = parts.compactMap(\.mountPoint)
        let names = Dictionary(parts.map { ($0.wholeDisk, $0.name) }, uniquingKeysWith: { "\($0), \($1)" })
        let label = names.values.sorted().map { "«\($0)»" }.joined(separator: ", ")
        if testMode {
            log("тест: извлечение \(label) пропущено")
            completion(false)
            return
        }
        setBusy("Извлекаю \(label)…")
        DispatchQueue.global().async {
            var waited = false
            while zerkaloMirrors(on: mounts).contains(where: zerkaloRunning) {
                if !waited {
                    waited = true
                    log("[ZERKALO] жду окончания зеркала перед извлечением \(label)")
                    DispatchQueue.main.async { self.setBusy("Жду окончания зеркала ZERKALO, потом извлеку \(label)…") }
                }
                Thread.sleep(forTimeInterval: 3)
            }
            let error = eject(wholes, names: names)
            DispatchQueue.main.async {
                self.setBusy(nil)
                self.volumesChanged()
                guard let error else {
                    completion(true)
                    return
                }
                guard interactive, attempt <= 3 else {
                    completion(false)
                    return
                }
                self.explainBusy(error, mounts: mounts) { retry in
                    if retry {
                        self.performEject(wholes, interactive: true, attempt: attempt + 1, completion: completion)
                    } else {
                        completion(false)
                    }
                }
            }
        }
    }

    /// Диск не извлёкся: показать, кто его держит; можно закрыть программы и повторить.
    func explainBusy(_ error: String, mounts: [String], completion: @escaping (Bool) -> Void) {
        setBusy("Ищу, кто держит диск…")
        DispatchQueue.global().async {
            let found = holders(mounts)
            DispatchQueue.main.async {
                self.setBusy(nil)
                let apps = found.filter { $0.app != nil }
                let others = found.filter { $0.app == nil }
                var text = error
                if found.isEmpty {
                    text += "\n\nОткрытых файлов не найдено — диск может быть занят Spotlight или системой. Подождите минуту и повторите."
                } else {
                    if !apps.isEmpty { text += "\n\nДиск используют программы: \(apps.map(\.name).joined(separator: ", "))." }
                    if !others.isEmpty { text += "\n\nСистемные процессы: \(Set(others.map(\.name)).sorted().joined(separator: ", "))." }
                }
                log("[ИЗВЛ] диск держат: \(found.map { "\($0.name) (\($0.pid))" }.joined(separator: ", "))")

                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Диск не извлечён"
                alert.informativeText = text
                if !apps.isEmpty { alert.addButton(withTitle: "Закрыть программы и извлечь") }
                alert.addButton(withTitle: "Повторить")
                let cancel = alert.addButton(withTitle: "Отмена")
                cancel.keyEquivalent = "\u{1b}"
                let answer = alert.runModal()
                let offset = apps.isEmpty ? 0 : 1
                if !apps.isEmpty && answer == .alertFirstButtonReturn {
                    self.closeApps(apps.compactMap(\.app)) { completion(true) }
                } else {
                    completion(answer.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + offset)
                }
            }
        }
    }

    /// Штатно закрывает программы (они могут спросить про несохранённое) и ждёт до 20 секунд.
    func closeApps(_ apps: [NSRunningApplication], then: @escaping () -> Void) {
        log("[ИЗВЛ] закрываю: \(apps.compactMap(\.localizedName).joined(separator: ", "))")
        apps.forEach { $0.terminate() }
        setBusy("Жду, пока закроются программы…")
        DispatchQueue.global().async {
            for _ in 0..<40 where apps.contains(where: { !$0.isTerminated }) { Thread.sleep(forTimeInterval: 0.5) }
            DispatchQueue.main.async {
                self.setBusy(nil)
                then()
            }
        }
    }

    // MARK: ZERKALO: зеркало и извлечение

    @objc func mirrorEjectOne(_ sender: NSMenuItem) {
        guard let wholeDisk = sender.representedObject as? String else { return }
        mirrorThenEject(wholeDisk)
    }

    /// Запускает все зеркала ZERKALO на этом диске, дожидается их и извлекает диск.
    func mirrorThenEject(_ wholeDisk: String) {
        guard busyText == nil else { return }
        let mounts = externalPartitions().filter { $0.wholeDisk == wholeDisk }.compactMap(\.mountPoint)
        let mirrors = zerkaloMirrors(on: mounts).filter(\.enabled)
        guard !mirrors.isEmpty, FileManager.default.isExecutableFile(atPath: zerkaloBinary) else {
            showMessage("Нет зеркал", "На этом диске нет зеркал ZERKALO или ZERKALO не установлен.")
            return
        }
        setBusy("ZERKALO: копирую \(mirrors.map { "«\($0.name)»" }.joined(separator: ", "))…")
        log("[ZERKALO] зеркало перед извлечением: \(mirrors.map(\.name).joined(separator: ", "))")
        DispatchQueue.global().async {
            while mirrors.contains(where: zerkaloRunning) { Thread.sleep(forTimeInterval: 3) }
            var errors: [String] = []
            for mirror in mirrors {
                let started = Date()
                let result = run(zerkaloBinary, ["--run", mirror.id])
                let ok = (zerkaloLastOK(mirror) ?? .distantPast) >= started.addingTimeInterval(-1)
                log("[ZERKALO] «\(mirror.name)»: код \(result.code)\(ok ? ", скопировано" : ", НЕ скопировано")")
                if !ok { errors.append("«\(mirror.name)»: \(result.output.isEmpty ? "код \(result.code)" : result.output)") }
            }
            DispatchQueue.main.async {
                self.setBusy(nil)
                if !errors.isEmpty {
                    self.showMessage("Зеркало не сделано", "\(errors.joined(separator: "\n"))\n\nДиск не извлечён. Подробности — в окне ZERKALO.")
                    return
                }
                self.performEject([wholeDisk], interactive: true) { ok in
                    if ok { notify("Зеркало сделано, диск извлечён", "Можно отключать кабель.") }
                }
            }
        }
    }

    // MARK: Проверка диска

    @objc func spotlightOne(_ sender: NSMenuItem) {
        guard let mount = sender.representedObject as? String else { return }
        toggleSpotlight(mount)
    }

    /// Включить или выключить индексацию Spotlight на подключённом томе (mdutil -i, пароль не нужен).
    func toggleSpotlight(_ mountPoint: String) {
        guard !mountPoint.isEmpty, !testMode else { return }
        let name = URL(fileURLWithPath: mountPoint).lastPathComponent
        DispatchQueue.global().async {
            let enable = !spotlightEnabled(mountPoint)
            let result = run("/usr/bin/mdutil", ["-i", enable ? "on" : "off", mountPoint])
            log("[SPOTLIGHT] «\(name)»: индексация \(enable ? "включена" : "выключена"): код \(result.code)")
            DispatchQueue.main.async {
                if result.code != 0 { self.showMessage("Spotlight на «\(name)» не переключился", result.output) }
                self.pushState()
            }
        }
    }

    @objc func verifyOne(_ sender: NSMenuItem) {
        guard let device = sender.representedObject as? String else { return }
        verify(device)
    }

    @objc func clearAllUnclean() {
        log("[АВАРИЯ] отметки сняты вручную: \(settings.unclean.keys.sorted().joined(separator: ", "))")
        settings.unclean = [:]
        settings.save()
        volumesChanged()
    }

    /// Диск, отключившийся аварийно, подключён снова — предложить проверку.
    func offerCheck(_ name: String, since: Date) {
        guard busyText == nil, !isAsking,
              let partition = externalPartitions().first(where: { $0.name == name && $0.mountPoint != nil }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "«\(name)» отключился без извлечения"
        alert.informativeText = "Это было \(shortDate(since)). Проверить файловую систему сейчас?\n\n"
            + "Проверка только читает диск. Если найдутся ошибки, DiskGuard предложит исправить их."
        alert.addButton(withTitle: "Проверить")
        alert.addButton(withTitle: "Позже")
        alert.addButton(withTitle: "Не нужно")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            verify(partition.device)
        case .alertThirdButtonReturn:
            settings.unclean[name] = nil
            settings.save()
            log("[АВАРИЯ] «\(name)»: проверка не нужна — отметка снята")
            volumesChanged()
        default:
            log("[АВАРИЯ] «\(name)»: проверка отложена")
        }
    }

    /// Диск с отметкой аварии вставлен (или его подключают из меню) — спросить, проверять ли его.
    func askMountUnclean(name: String, device: String) {
        guard !askingMount.contains(device) else { return }
        if isAsking {   // открыт вопрос о выходе из сеанса — спросить после него
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.askMountUnclean(name: name, device: device) }
            return
        }
        askingMount.insert(device)
        defer { askingMount.remove(device) }
        autoMountTried.insert(device)   // сам не подключать — ждёт выбора
        let since = settings.unclean[name] ?? Date()

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "«\(name)» отключился без извлечения"
        alert.informativeText = "Это было \(shortDate(since)). Перед подключением диск нужно проверить и исправить — "
            + "на exFAT macOS не подключает диск после обрыва, пока на нём есть ошибки, даже только для чтения.\n\n"
            + "• Исправить и подключить — то же, что «Первая помощь» в Дисковой утилите. "
            + "Обычно исправляется только служебная область диска, но файл, который записывался в момент обрыва, может пострадать. "
            + "На большом диске это может занять 10–20 минут, всё это время диск недоступен.\n"
            + "• Не подключать — подключить позже из меню DiskGuard."
        alert.addButton(withTitle: "Исправить и подключить")
        alert.addButton(withTitle: "Не подключать")
        if alert.runModal() == .alertFirstButtonReturn {
            log("[АВАРИЯ] «\(name)»: выбрано «Исправить и подключить»")
            repair(device, name: name)
        } else {
            log("[АВАРИЯ] «\(name)»: не подключать — диск ждёт, подключить можно из меню")
        }
    }

    /// Проверка файловой системы (diskutil verifyVolume). exFAT/FAT проверяются только отключёнными —
    /// тогда том на время отключается и подключается обратно.
    func verify(_ device: String) {
        guard busyText == nil,
              let partition = externalPartitions().first(where: { $0.device == device }) else { return }
        let name = partition.name
        if let mount = partition.mountPoint, zerkaloMirrors(on: [mount]).contains(where: zerkaloRunning) {
            showMessage("Идёт зеркалирование", "Сейчас ZERKALO копирует на «\(name)». Запустите проверку после окончания.")
            return
        }
        verifying = true
        setBusy("Проверяю «\(name)»… не отключайте диск")
        volumesChanged()
        log("[ПРОВЕРКА] проверка «\(name)» (\(device))")
        DispatchQueue.global().async {
            var result = diskutil(["verifyVolume", device])
            var remount = false
            if result.code != 0, partition.mountPoint != nil, result.output.lowercased().contains("unmount"), !self.testMode {
                log("[ПРОВЕРКА] «\(name)» проверяется только отключённым — отключаю на время проверки")
                let unmount = diskutil(["unmount", device])
                if unmount.code == 0 {
                    remount = true
                    result = diskutil(["verifyVolume", device])
                } else {
                    result = (unmount.code, "Не удалось отключить том для проверки: \(unmount.output)")
                }
            }
            if remount {
                allowMount([device])
                let readOnly = partition.mountPoint.map(isReadOnly) ?? false
                diskutil(readOnly ? ["mount", "readOnly", device] : ["mount", device])
            }
            let tail = result.output.split(separator: "\n").suffix(8).joined(separator: "\n")
            log("[ПРОВЕРКА] «\(name)»: код \(result.code) — \(tail.replacingOccurrences(of: "\n", with: " | "))")
            DispatchQueue.main.async {
                self.verifying = false
                self.setBusy(nil)
                self.volumesChanged()
                if result.code == 0 {
                    self.settings.unclean[name] = nil
                    self.settings.save()
                    self.volumesChanged()
                    notify("«\(name)»: ошибок нет", "Проверка файловой системы прошла успешно.")
                    self.showMessage("«\(name)»: ошибок нет", "Проверка файловой системы прошла успешно.", style: .informational)
                } else {
                    self.offerRepair(device, name: name, details: tail)
                }
            }
        }
    }

    /// Проверка нашла ошибки — исправить (diskutil repairVolume, как «Первая помощь»).
    func offerRepair(_ device: String, name: String, details: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "«\(name)»: проверка не прошла"
        alert.informativeText = "\(details)\n\nИсправить ошибки? Это то же, что «Первая помощь» в Дисковой утилите: "
            + "том будет отключён на время исправления. Важное лучше заранее скопировать."
        alert.addButton(withTitle: "Исправить")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn, !testMode else { return }
        repair(device, name: name)
    }

    /// Исправить файловую систему (diskutil repairVolume: проверка + исправление) и подключить раздел.
    func repair(_ device: String, name: String) {
        guard busyText == nil else { return }
        verifying = true
        setBusy("Исправляю «\(name)»… не отключайте диск")
        volumesChanged()
        log("[ПРОВЕРКА] исправление «\(name)» (\(device))")
        DispatchQueue.global().async {
            let result = diskutil(["repairVolume", device])
            allowMount([device])
            diskutil(["mount", device])
            let tail = result.output.split(separator: "\n").suffix(8).joined(separator: "\n")
            log("[ПРОВЕРКА] исправление «\(name)»: код \(result.code) — \(tail.replacingOccurrences(of: "\n", with: " | "))")
            DispatchQueue.main.async {
                self.verifying = false
                self.setBusy(nil)
                if result.code == 0 {
                    self.settings.unclean[name] = nil
                    self.settings.save()
                }
                self.volumesChanged()
                self.showMessage(result.code == 0 ? "«\(name)» исправлен" : "«\(name)» исправить не удалось", tail,
                                 style: result.code == 0 ? .informational : .warning)
            }
        }
    }

    // MARK: SMART

    /// SMART подключённых дисков раз в 6 часов; рост переназначенных/ожидающих секторов — предупреждение.
    func refreshSmart(_ wholeDisks: Set<String>) {
        for whole in wholeDisks where !whole.isEmpty && !smartInFlight.contains(whole) {
            if let cached = smartCache[whole], Date().timeIntervalSince(cached.date) < 6 * 3600 { continue }
            smartInFlight.insert(whole)
            DispatchQueue.global().async {
                let info = readSmart(whole)
                DispatchQueue.main.async {
                    self.smartInFlight.remove(whole)
                    self.smartCache[whole] = info
                    self.compareSmart(info)
                    self.pushState()
                }
            }
        }
        for whole in smartCache.keys where !wholeDisks.contains(whole) { smartCache[whole] = nil }
    }

    func compareSmart(_ info: SmartInfo) {
        if info.level == "bad" {
            log("[SMART] ВНИМАНИЕ: диск сообщает о неисправности — \(info.text)")
            notify("SMART: диск неисправен", "Скопируйте важные данные. \(info.text)")
        }
        guard let serial = info.serial, let counters = info.counters else { return }
        if let baseline = settings.smartBaseline[serial], zip(counters, baseline).contains(where: { $0 > $1 }) {
            log("[SMART] ВНИМАНИЕ: выросли счётчики плохих секторов: \(baseline) → \(counters)")
            notify("SMART: диск стареет", "Выросло число плохих секторов (\(baseline) → \(counters)). Проверьте резервные копии.")
        }
        if settings.smartBaseline[serial] != counters {
            settings.smartBaseline[serial] = counters
            settings.save()
        }
    }

    // MARK: Авто-извлечение при простое

    /// Диск не читался и не писался N минут — извлечь (если не идёт зеркало и нет другой работы).
    func checkIdle() {
        let minutes = settings.idleEjectMinutes
        guard minutes > 0, busyText == nil, !isAsking else {
            ioActivity = [:]
            return
        }
        let now = Date()
        let wholes = Set(guardedMounted.values)
        for whole in wholes where !whole.isEmpty {
            guard let bytes = diskIOBytes(whole) else { continue }
            guard let previous = ioActivity[whole], previous.bytes == bytes else {
                ioActivity[whole] = (bytes, now)
                continue
            }
            guard now.timeIntervalSince(previous.since) >= Double(minutes * 60) else { continue }
            ioActivity[whole] = (bytes, now)
            let names = guardedMounted.filter { $0.value == whole }.keys.sorted()
            let mounts = externalVolumes().filter { $0.wholeDisk == whole }.map(\.path)
            if zerkaloMirrors(on: mounts).contains(where: zerkaloRunning) { continue }
            log("[ИЗВЛ] «\(names.joined(separator: ", "))» без активности \(minutes) мин — авто-извлечение")
            performEject([whole], interactive: false) { ok in
                if ok {
                    notify("Диск извлечён", "«\(names.joined(separator: ", "))» не использовался \(minutes) мин.")
                } else {
                    log("[ИЗВЛ] авто-извлечение не удалось — попробую после следующего простоя")
                }
            }
        }
        for whole in ioActivity.keys where !wholes.contains(whole) { ioActivity[whole] = nil }
    }

    // MARK: Горячая клавиша ⌃⌥⌘E

    func installHotKeyHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { guardInstance?.ejectAll() }
            return noErr
        }, 1, &spec, nil, nil)
    }

    func applyHotKey() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        guard settings.hotkey else { return }
        let id = EventHotKeyID(signature: OSType(0x4447_5244), id: 1)   // 'DGRD'
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_E), UInt32(cmdKey | optionKey | controlKey), id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { log("горячая клавиша ⌃⌥⌘E занята другой программой (код \(status))") }
    }

    // MARK: Окно DiskGuard

    @objc func openLog() {
        NSWorkspace.shared.open(logURL)
    }

    func showMessage(_ title: String, _ text: String, style: NSAlert.Style = .warning) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    @objc func showWindow() {
        if window == nil { buildWindow() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        pushState()
    }

    /// Окно с веб-интерфейсом из Contents/Resources/ui (стиль ZERKALO), тёмный заголовок.
    func buildWindow() {
        let size = NSRect(x: 0, y: 0, width: 800, height: 760)
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "guard")
        let web = WKWebView(frame: size, configuration: config)
        web.setValue(false, forKey: "drawsBackground")

        let win = NSWindow(contentRect: size, styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "DISKGUARD.v\(appVersion)-VLT"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(red: 0.24, green: 0.20, blue: 0.28, alpha: 1)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = web
        win.center()
        win.setFrameAutosaveName("DiskGuard")
        win.setContentSize(size.size)   // прежний сохранённый размер (v1.0) меньше

        let uiFolder = Bundle.main.resourceURL!.appendingPathComponent("ui")
        web.loadFileURL(uiFolder.appendingPathComponent("index.html"), allowingReadAccessTo: uiFolder)
        window = win
        webView = web
    }

    /// Окно закрыто — веб-движок выгружается из памяти; при открытии окно строится заново.
    func windowWillClose(_ notification: Notification) {
        guard let closing = window, notification.object as? NSWindow === closing else { return }
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "guard")
        webView = nil
        window = nil
        DispatchQueue.main.async { closing.contentView = nil }
    }

    // Окно не в работе (сзади или миниатюрой Stage Manager) — бегущая строка стоит, частый опрос дисков выключен.
    func applicationDidResignActive(_ notification: Notification) { setPaused(true) }

    func applicationDidBecomeActive(_ notification: Notification) {
        setPaused(false)
        pushState()
    }

    func setPaused(_ paused: Bool) {
        webView?.evaluateJavaScript("document.body && document.body.classList.toggle('paused', \(paused))")
    }

    /// Команды из окна.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let command = body["cmd"] as? String else { return }
        let disk = body["disk"] as? String ?? ""
        let idle = busyText == nil
        switch command {
        case "ready":       // страница загрузилась — отдать состояние целиком
            lastPushed = ""
            setPaused(!NSApp.isActive)
            pushState()
        case "poll":        if NSApp.isActive { pushState() }   // в фоне хватает проверки раз в минуту
        case "mount":       if idle && !disk.isEmpty { mount([disk]) }
        case "mountAll":    if idle { mountAll() }
        case "eject":       if idle && !disk.isEmpty { requestEject([disk]) }
        case "ejectAll":    if idle { ejectAll() }
        case "mirrorEject": if idle && !disk.isEmpty { mirrorThenEject(disk) }
        case "verify":      if idle && !disk.isEmpty { verify(disk) }
        case "open":        NSWorkspace.shared.open(URL(fileURLWithPath: disk))
        case "log":         openLog()
        case "guard":       toggleGuard(disk)
        case "spotlight":   toggleSpotlight(disk)
        case "clearUnclean":
            settings.unclean[disk] = nil
            settings.save()
            log("[АВАРИЯ] «\(disk)»: отметка снята вручную")
            volumesChanged()
        case "idle":
            let steps = [0, 15, 30, 60, 120]
            settings.idleEjectMinutes = steps[((steps.firstIndex(of: settings.idleEjectMinutes) ?? 0) + 1) % steps.count]
            settings.save()
            ioActivity = [:]
            log("авто-извлечение при простое: \(settings.idleEjectMinutes == 0 ? "выключено" : "\(settings.idleEjectMinutes) мин")")
            pushState()
        case "lid":
            settings.lidReminder.toggle()
            settings.save()
            batteryReminded = false
            pushState()
        case "hotkey":
            settings.hotkey.toggle()
            settings.save()
            applyHotKey()
            pushState()
        default:
            pushState()
        }
    }

    /// Включить или снять охрану тома (список охраняемых дисков).
    func toggleGuard(_ name: String) {
        guard !name.isEmpty else { return }
        if settings.isGuarded(name) {
            settings.ignored.append(name)
            settings.unclean[name] = nil
            log("«\(name)»: охрана снята")
        } else {
            settings.ignored.removeAll { $0 == name }
            log("«\(name)»: под охраной")
        }
        settings.save()
        volumesChanged()
    }

    /// Отдаёт окну состояние: диски, охрана, проверки, ZERKALO, SMART, настройки, хвост лога.
    func pushState() {
        guard let web = webView, window?.isVisible == true else { return }
        let snapshot = settings
        let checks = systemChecks
        let smart = smartCache
        let busy = busyText ?? ""
        let busyFor = busyText == nil ? 0 : Int(Date().timeIntervalSince(busySince))
        let locked = hasAssertion
        DispatchQueue.global().async {
            let disks: [[String: Any]] = externalPartitions().map { partition in
                var free: Int64 = 0
                var fileSystem = ""
                var zerkalo = ""
                var zerkaloClass = ""
                var spotlight = false
                if let mount = partition.mountPoint {
                    spotlight = spotlightEnabled(mount)
                    let values = try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTypeNameKey])
                    free = Int64(values?.volumeAvailableCapacity ?? 0)
                    fileSystem = values?.volumeTypeName ?? ""
                    let mirrors = zerkaloMirrors(on: [mount])
                    if let running = mirrors.first(where: zerkaloRunning) {
                        zerkalo = "КОПИРУЕТ «\(running.name)»"
                        zerkaloClass = "run"
                    } else if !mirrors.isEmpty {
                        let last = mirrors.compactMap(zerkaloLastOK).max()
                        zerkalo = last.map { "зеркало \(ago($0))" } ?? "зеркала ещё не было"
                        zerkaloClass = last.map { Date().timeIntervalSince($0) < 86400 ? "good" : "warn" } ?? "warn"
                    }
                }
                let smartInfo = smart[partition.wholeDisk]
                return ["name": partition.name, "device": partition.device, "whole": partition.wholeDisk,
                        "mount": partition.mountPoint ?? "", "size": partition.size, "free": free, "fs": fileSystem,
                        "guarded": snapshot.isGuarded(partition.name), "spotlight": spotlight,
                        "unclean": snapshot.unclean[partition.name].map(shortDate) ?? "",
                        "syscheck": checks[partition.device] ?? "",
                        "zerkalo": zerkalo, "zerkaloClass": zerkaloClass,
                        "smart": smartInfo?.text ?? (partition.mountPoint == nil ? "" : "читаю…"),
                        "smartClass": smartInfo?.level ?? ""]
            }
            let absentUnclean = snapshot.unclean.keys.sorted().filter { name in !disks.contains { ($0["name"] as? String) == name } }
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            let tail = Array(logText.split(separator: "\n").suffix(150)).map(String.init)
            let state: [String: Any] = [
                "disks": disks, "sleepLocked": locked, "busy": busy, "busyFor": busyFor, "log": tail,
                "uncleanAbsent": absentUnclean, "version": appVersion,
                "settings": ["idle": snapshot.idleEjectMinutes, "lid": snapshot.lidReminder, "hotkey": snapshot.hotkey],
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: state, options: .sortedKeys),
                  let json = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard web === self.webView, json != self.lastPushed else { return }
                self.lastPushed = json
                web.evaluateJavaScript("window.diskguardRender && window.diskguardRender(\(json))")
            }
        }
    }

    // Повторный запуск из Finder/Launchpad — показать окно.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    // Уведомление показывается и когда DiskGuard активен; нажатие — открыть окно.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { self.showWindow() }
        completionHandler()
    }

    // MARK: Выход из сеанса / выключение

    /// Завершение по просьбе пользователя: код 0 — launchd не перезапускает (KeepAlive только после сбоя).
    @objc func quitApp() {
        log("завершение по команде пользователя")
        exit(0)
    }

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
        let volumes = externalVolumes().filter { settings.isGuarded($0.name) }
        let partitions = externalPartitions()
        let checking = runningSystemChecks().compactMap { device, _ in partitions.first { $0.device == device }?.name }
        log("запрос: \(action); внешние диски: \(volumes.map(\.name)); проверка macOS: \(checking)")
        if volumes.isEmpty && checking.isEmpty && !verifying { return .terminateNow }

        isAsking = true
        DispatchQueue.main.async {
            if volumes.isEmpty {
                self.askDuringCheck(action: action, names: checking)
            } else {
                self.ask(action: action, volumes: volumes)
            }
        }
        return .terminateLater
    }

    /// Выключение во время проверки диска прервёт её — спросить.
    func askDuringCheck(action: String, names: [String]) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Идёт проверка диска"
        let label = names.isEmpty ? "диска" : names.map { "«\($0)»" }.joined(separator: ", ")
        alert.informativeText = "Сейчас идёт проверка \(label). \(action.capitalized) прервёт её, и диск снова придётся проверять."
        let cancel = alert.addButton(withTitle: "Отмена")
        cancel.keyEquivalent = "\r"
        let proceed = alert.addButton(withTitle: "Прервать и продолжить")
        proceed.keyEquivalent = ""
        if testMode {
            let timer = Timer(timeInterval: 3, repeats: false) { _ in cancel.performClick(nil) }
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
        let answer = alert.runModal()
        log("ответ (идёт проверка): \(answer == .alertSecondButtonReturn ? "продолжить" : "отмена")")
        finish(allow: answer == .alertSecondButtonReturn && !testMode)
    }

    /// Спрашивает подтверждение, извлекает диски и разрешает или отменяет завершение сеанса.
    /// «Отмена» — кнопка по умолчанию (Return/Esc), извлечение — только явным нажатием.
    func ask(action: String, volumes: [ExternalVolume]) {
        NSApp.activate(ignoringOtherApps: true)
        let mirrors = zerkaloMirrors(on: volumes.map(\.path)).filter(zerkaloRunning)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Подключён внешний диск"
        var text = "\(volumes.map { "«\($0.name)»" }.joined(separator: ", ")) ещё подключён.\n\nИзвлечь диск и продолжить: \(action)?"
        if !mirrors.isEmpty {
            text += "\n\nСейчас идёт зеркалирование ZERKALO (\(mirrors.map { "«\($0.name)»" }.joined(separator: ", "))): DiskGuard дождётся его окончания и потом извлечёт диск."
        }
        alert.informativeText = text
        let cancelButton = alert.addButton(withTitle: "Отмена")
        cancelButton.keyEquivalent = "\r"
        let ejectButton = alert.addButton(withTitle: mirrors.isEmpty ? "Извлечь и продолжить" : "Дождаться, извлечь и продолжить")
        ejectButton.keyEquivalent = ""

        if testMode {
            // В тесте через 3 секунды «нажимается» Отмена — как настоящий клик.
            let timer = Timer(timeInterval: 3, repeats: false) { _ in cancelButton.performClick(nil) }
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
        let answer = alert.runModal()
        log("ответ в окне: \(answer == .alertSecondButtonReturn ? "Извлечь и продолжить" : "Отмена") (\(answer.rawValue))")

        guard answer == .alertSecondButtonReturn else {
            log("отменено — \(action) остановлен(о)")
            finish(allow: false)
            return
        }
        performEject(volumes.map(\.wholeDisk), interactive: true) { ok in
            if ok {
                // Штатно извлечены — при следующем запуске не считать их пропавшими.
                for volume in volumes { self.settings.mountedSeen[volume.name] = nil }
                self.settings.save()
                log("диски извлечены — продолжаю: \(action)")
            } else {
                log("диски не извлечены — \(action) остановлен(о)")
            }
            self.finish(allow: ok)
        }
    }

    func finish(allow: Bool) {
        isAsking = false
        NSApp.reply(toApplicationShouldTerminate: allow)
    }
}

if CommandLine.arguments.contains("--list") {
    for volume in externalVolumes() { print("подключён\t\(volume.name)\t\(volume.path)\t\(volume.wholeDisk)") }
    for partition in externalPartitions() { print("раздел\t\(partition.name)\t\(partition.device)\t\(partition.mountPoint ?? "-")") }
    for (device, elapsed) in runningSystemChecks() { print("fsck\t\(device)\t\(elapsed)") }
    let mounts = externalVolumes().map(\.path)
    for mirror in zerkaloMirrors(on: mounts) {
        print("zerkalo\t\(mirror.name)\tидёт: \(zerkaloRunning(mirror))\tпоследнее: \(zerkaloLastOK(mirror).map(ago) ?? "-")")
    }
    for whole in Set(externalVolumes().map(\.wholeDisk)) {
        print("io\t\(whole)\t\(diskIOBytes(whole).map(String.init) ?? "-")")
        print("smart\t\(whole)\t\(readSmart(whole).text)")
    }
    print("батарея\t\(onBattery())")
    if CommandLine.arguments.contains("--holders") {
        for holder in holders(mounts) { print("держит\t\(holder.name)\t\(holder.pid)\t\(holder.app != nil ? "программа" : "система")") }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = Guard()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
