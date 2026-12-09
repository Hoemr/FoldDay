import AppKit
import ApplicationServices
import Combine
import CoreBluetooth
import IOBluetooth
import IOKit.pwr_mgt
import OSLog
import Security

struct ProximityDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    var rssi: Int? = nil
}

enum CredentialAccess: String {
    case missing
    case available
    case authorizationRequired = "authorization required"
}

final class ProximityController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var profile = ProximityProfile()
    @Published private(set) var devices: [ProximityDevice] = []
    @Published private(set) var discovered: [ProximityDevice] = []
    @Published private(set) var discovering = false
    @Published private(set) var nearby = false
    @Published private(set) var accessibilityAllowed = false
    @Published private(set) var credentialAccess: CredentialAccess = .missing
    @Published private(set) var status = "蓝牙感应已关闭"
    @Published private(set) var error: String?

    var hasCredential: Bool { credentialAccess != .missing }
    static var currentCredentialAccess: CredentialAccess { UnlockCredential.access }

    private let defaults = UserDefaults.standard
    private let assertion = DesktopAssertion(name: "FoldDay: Bluetooth device nearby")
    private let log = Logger(subsystem: "local.lidawake", category: "proximity")
    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var names: [UUID: String] = [:]
    private var evidence: [UUID: ProximityEvidence] = [:]
    private var nearbyIDs: Set<UUID> = []
    private var signalExpiry: Timer?
    private var readRSSI: Timer?
    private var displayWakeAssertion: IOPMAssertionID = 0
    private var session = ProximitySession()
    private var desktopAvailable = false
    private var systemSleeping = false
    private var displaySleeping = false
    private var pendingUnlock: DispatchWorkItem?
    private var editingPassword = false

    override init() {
        super.init()
        profile = defaults.data(forKey: "proximityProfile")
            .flatMap { try? JSONDecoder().decode(ProximityProfile.self, from: $0) }
            ?? ProximityProfile()
        refreshNames()
        refreshPermissions()

        let workspace = NSWorkspace.shared.notificationCenter
        NotificationCenter.default.addObserver(self, selector: #selector(refreshPermissions),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displayDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displayDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenDidUnlock), name: .init("com.apple.screenIsUnlocked"), object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        signalExpiry?.invalidate()
        readRSSI?.invalidate()
    }

    func setDiscovery(_ active: Bool) {
        guard discovering != active else { return }
        discovering = active
        discovered = []
        error = nil
        stopMonitoring()
        session = ProximitySession()
        refreshMonitoring()
    }

    func addDevice(_ id: UUID) {
        guard discovering, let candidate = discovered.first(where: { $0.id == id }) else { return }
        var updated = profile
        guard updated.add(id, label: candidate.name) else { return }
        save(updated)
        discovered.removeAll { $0.id == id }
        refreshNames()
    }

    func removeDevice(_ id: UUID) {
        var updated = profile
        updated.remove(id)
        save(updated)
        names.removeValue(forKey: id)
        stopMonitoring()
        session = ProximitySession()
        refreshNames()
        refreshMonitoring()
    }

    func set<Value: Equatable>(_ key: WritableKeyPath<ProximityOptions, Value>, to value: Value) {
        var profile = profile
        guard profile.options[keyPath: key] != value else { return }
        let previous = profile.options
        profile.options[keyPath: key] = value
        save(profile)
        if profile.options.enabled != previous.enabled ||
           profile.options.useConnectedRSSI != previous.useConnectedRSSI {
            stopMonitoring()
            session = ProximitySession()
        } else if profile.options.unlockRSSI != previous.unlockRSSI ||
                  profile.options.lockRSSI != previous.lockRSSI ||
                  profile.options.lockDelay != previous.lockDelay ||
                  profile.options.signalTimeout != previous.signalTimeout ||
                  profile.options.unlockRequiresAll != previous.unlockRequiresAll ||
                  profile.options.lockRequiresAll != previous.lockRequiresAll {
            resetEvidence()
            session = ProximitySession()
        }
        refreshPermissions()
        refreshMonitoring()
        updateDisplayAssertion()
    }

    private func save(_ profile: ProximityProfile) {
        self.profile = profile
        defaults.set(try? JSONEncoder().encode(profile), forKey: "proximityProfile")
    }

    func setDesktopAvailable(_ available: Bool) {
        guard desktopAvailable != available else { return }
        desktopAvailable = available
        if !available { session = ProximitySession() }
        refreshMonitoring()
    }

    @objc func refreshPermissions() {
        accessibilityAllowed = AXIsProcessTrusted() && CGPreflightPostEventAccess()
        if ScreenSession.isLocked == false {
            credentialAccess = Self.currentCredentialAccess
        }
    }

    func authorizeSavedPassword() {
        guard ScreenSession.isLocked == false, credentialAccess == .authorizationRequired, !editingPassword else { return }
        editingPassword = true
        cancelPendingUnlock()
        defer { editingPassword = false }
        _ = UnlockCredential.read(promptForAccess: true)
        refreshPermissions()
        error = credentialAccess == .available ? nil : "请在系统钥匙串提示中选择「始终允许」，以便锁屏后自动解锁。"
    }

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshPermissions()
    }

    func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }

    func openBluetoothPermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url)
        }
    }

    func editPassword() {
        guard ScreenSession.isLocked == false else { return }
        error = nil
        editingPassword = true
        cancelPendingUnlock()
        defer { editingPassword = false }

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 270, height: 24))
        field.placeholderString = tr("当前 Mac 账户的登录密码")
        let alert = NSAlert()
        alert.messageText = tr(hasCredential ? "更改自动解锁密码" : "设置自动解锁密码")
        alert.informativeText = tr("折昼将密码保存在本机钥匙串，并在设备返回时用它解锁当前会话。")
        alert.accessoryView = field
        alert.addButton(withTitle: tr("存入钥匙串"))
        alert.addButton(withTitle: tr("取消"))
        if hasCredential { alert.addButton(withTitle: tr("删除已存密码")) }
        alert.window.initialFirstResponder = field
        let choice = alert.runModal()
        defer { field.stringValue = "" }
        if choice == .alertFirstButtonReturn {
            guard !field.stringValue.isEmpty else {
                error = "请输入当前 Mac 账户的登录密码。"
                return
            }
            if UnlockCredential.store(Data(field.stringValue.utf8)) { refreshPermissions() }
            else { error = "无法写入本机钥匙串。" }
        } else if choice == .alertThirdButtonReturn {
            if UnlockCredential.remove() { credentialAccess = .missing }
            else { error = "无法删除折昼保存的钥匙串密码。" }
        }
    }

    private var monitoringEnabled: Bool {
        !discovering && profile.options.enabled && !profile.devices.isEmpty
    }

    private func refreshMonitoring() {
        guard discovering || monitoringEnabled else {
            stopMonitoring()
            status = profile.options.enabled ? "请先添加蓝牙设备" : "蓝牙感应已关闭"
            return
        }
        guard desktopAvailable, !systemSleeping else {
            stopMonitoring()
            if !desktopAvailable { status = "合盖且无外屏时暂停蓝牙感应" }
            else { status = "系统睡眠期间暂停" }
            return
        }
        if central == nil {
            status = "正在启用蓝牙"
            central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    private func stopMonitoring() {
        if let central {
            if central.state == .poweredOn {
                central.stopScan()
                for peripheral in peripherals.values { central.cancelPeripheralConnection(peripheral) }
            }
        }
        central = nil
        peripherals.removeAll()
        readRSSI?.invalidate()
        readRSSI = nil
        resetEvidence()
    }

    private func resetEvidence() {
        signalExpiry?.invalidate()
        signalExpiry = nil
        evidence.removeAll()
        nearbyIDs.removeAll()
        cancelPendingUnlock()
        releaseDisplayWakeAssertion()
        if nearby { nearby = false }
        updateDeviceSignals()
        updateDisplayAssertion()
    }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard manager === central else { return }
        guard manager.state == .poweredOn else {
            peripherals.removeAll()
            discovered = []
            readRSSI?.invalidate()
            readRSSI = nil
            resetEvidence()
            session = ProximitySession()
            switch manager.state {
            case .unauthorized: status = "需要 macOS 蓝牙权限"
            case .poweredOff: status = "蓝牙已关闭"
            case .unsupported: status = "此 Mac 不支持蓝牙低功耗"
            default: status = "正在等待蓝牙"
            }
            return
        }
        status = discovering ? "正在扫描附近的蓝牙设备" : "正在查找已选设备"
        if monitoringEnabled && profile.options.useConnectedRSSI {
            for peripheral in manager.retrievePeripherals(withIdentifiers: profile.devices) {
                track(peripheral, with: manager)
            }
        }
        manager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: !discovering])
    }

    func centralManager(_ manager: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard manager === central else { return }
        let id = peripheral.identifier
        let label = [advertisementData[CBAdvertisementDataLocalNameKey] as? String, peripheral.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if discovering {
            guard !profile.devices.contains(id), let label, (-126..<0).contains(RSSI.intValue) else { return }
            // Keep rows in discovery order so the target of an Add click stays in place.
            if let index = discovered.firstIndex(where: { $0.id == id }) {
                if discovered[index].rssi != RSSI.intValue { discovered[index].rssi = RSSI.intValue }
            } else {
                discovered.append(ProximityDevice(id: id, name: label, rssi: RSSI.intValue))
            }
            return
        }
        guard monitoringEnabled, profile.devices.contains(id) else { return }
        if let label, names[peripheral.identifier] != label {
            names[peripheral.identifier] = label
            refreshNames()
        }
        if profile.options.useConnectedRSSI, peripherals[peripheral.identifier] == nil {
            track(peripheral, with: manager)
        }
        // A connected peripheral may advertise even while link RSSI reads are failing.
        observe(id, rssi: RSSI.intValue)
    }

    private func track(_ peripheral: CBPeripheral, with manager: CBCentralManager) {
        peripherals[peripheral.identifier] = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected { centralManager(manager, didConnect: peripheral) }
        else if peripheral.state == .disconnected { manager.connect(peripheral) }
    }

    func centralManager(_ manager: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard manager === central, peripherals[peripheral.identifier] === peripheral else { return }
        peripheral.readRSSI()
        guard readRSSI == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.sampleConnectedPeripherals() }
        readRSSI = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func sampleConnectedPeripherals() {
        guard central?.state == .poweredOn else { return }
        for peripheral in peripherals.values where peripheral.state == .connected { peripheral.readRSSI() }
    }

    func centralManager(_ manager: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard manager === central, peripherals[peripheral.identifier] === peripheral else { return }
        if (error as? CBError)?.code == .peerRemovedPairingInformation {
            // Keep this record so every advertisement does not trigger another failed connection.
            log.notice("Selected device no longer has the BLE pairing; listening for advertisements")
            return
        }
        forgetConnection(peripheral, from: manager)
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        forgetConnection(peripheral, from: manager)
    }

    private func forgetConnection(_ peripheral: CBPeripheral, from manager: CBCentralManager) {
        guard manager === central, peripherals[peripheral.identifier] === peripheral else { return }
        peripherals.removeValue(forKey: peripheral.identifier)
        if !peripherals.values.contains(where: { $0.state == .connected }) {
            readRSSI?.invalidate()
            readRSSI = nil
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, peripherals[peripheral.identifier] === peripheral else { return }
        observe(peripheral.identifier, rssi: RSSI.intValue)
    }

    private func observe(_ id: UUID, rssi: Int) {
        guard monitoringEnabled else { return }
        let options = profile.options
        let now = ProcessInfo.processInfo.systemUptime
        let hadSignal = evidence[id]?.filteredRSSI != nil
        guard evidence[id, default: ProximityEvidence()].observe(
            rssi: rssi, now: now, unlockRSSI: options.unlockRSSI, lockRSSI: options.lockRSSI
        ) else { return }
        if !hadSignal { log.notice("Received a fresh reading from a selected Bluetooth device") }
        updatePresence(now)
        scheduleExpiry(now)
    }

    private func scheduleExpiry(_ now: TimeInterval) {
        guard let oldest = evidence.values.compactMap({ item in
                  item.filteredRSSI == nil ? nil : item.lastSampleAt
              }).min() else { return }
        let timeout = profile.options.signalTimeout
        let fireDate = Date(timeIntervalSinceNow: max(0.01, oldest + Double(timeout) - now))
        if let timer = signalExpiry {
            timer.fireDate = fireDate
            return
        }
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.signalExpiry = nil
            let now = ProcessInfo.processInfo.systemUptime
            self.updatePresence(now)
            self.scheduleExpiry(now)
        }
        signalExpiry = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updatePresence(_ now: TimeInterval) {
        guard monitoringEnabled else { return }
        let options = profile.options
        let timeout = Double(options.signalTimeout)
        let delay = Double(options.lockDelay)
        let tracked = profile.devices
        for id in tracked {
            guard let item = evidence[id], let last = item.lastSampleAt else { continue }
            if now - last >= timeout {
                evidence[id]?.expireSignal()
                nearbyIDs.remove(id)
            } else if item.isStablyClose(now: now) {
                nearbyIDs.insert(id)
            } else if item.isWeak(now: now, delay: delay) {
                nearbyIDs.remove(id)
            }
        }
        let near = options.unlockRequiresAll ? tracked.allSatisfy(nearbyIDs.contains) : !nearbyIDs.isEmpty
        if nearby != near { nearby = near }
        updateDeviceSignals()
        let hasSignal = devices.contains { $0.rssi != nil }
        let display = near ? "已确认设备在附近" : (hasSignal ? "正在测量设备距离" : "等待有效蓝牙信号")
        if status != display { status = display }
        updateDisplayAssertion()
        guard !editingPassword, let locked = ScreenSession.isLocked else { return }
        if locked { session.screenLocked(at: now) }
        if hasFreshNearbyDevice(at: now) {
            session.sawNearby()
            // A dark wake can deliver Bluetooth data without an awake desktop.
            if locked, !displaySleeping, !MacStatus.hasAwakeDisplay {
                displaySleeping = true
                cancelPendingUnlock()
            }
            if displaySleeping {
                wakeDisplayIfEnabled()
            } else if locked {
                scheduleUnlock(at: now)
            }
            return
        }
        guard !locked, !near, options.lockOnDeparture, session.wasNearby else { return }
        let readings = tracked.map { evidence[$0] ?? ProximityEvidence() }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .init(rawValue: UInt32.max)!)
        guard AutomaticLockSafety.reason(evidence: readings, requireAllAway: options.lockRequiresAll,
                                         now: now, idleSeconds: idle,
                                         awayDelay: delay, signalTimeout: timeout) != nil else { return }
        let didLock = ScreenSession.lock()
        session.requestedLock()
        if didLock {
            log.notice("Locked the screen after measured departure")
        } else {
            error = "macOS 未接受自动锁屏请求。"
        }
    }

    private func updateDisplayAssertion() {
        _ = assertion.setActive(central != nil && nearby && !displaySleeping &&
                                profile.options.keepDisplayAwake && ScreenSession.isLocked == false)
    }

    private func hasFreshNearbyDevice(at now: TimeInterval, lockedSince: TimeInterval? = nil) -> Bool {
        let close = profile.devices.map { id in
            if let lockedSince {
                return evidence[id]?.confirmsUnlock(now: now, lockedSince: lockedSince,
                                                    unlockRSSI: profile.options.unlockRSSI) == true
            }
            return evidence[id]?.isStablyClose(now: now) == true
        }
        guard !close.isEmpty else { return false }
        return profile.options.unlockRequiresAll ? close.allSatisfy { $0 } : close.contains(true)
    }

    private func wakeDisplayIfEnabled() {
        guard profile.options.wakeDisplay, session.requestDisplayWake() else { return }
        let result = IOPMAssertionDeclareUserActivity("FoldDay: nearby Bluetooth device" as CFString,
            kIOPMUserActiveLocal, &displayWakeAssertion)
        if result == kIOReturnSuccess {
            log.notice("Requested display wake after fresh nearby Bluetooth readings")
        } else {
            error = "macOS 未接受蓝牙唤醒屏幕请求。"
            log.error("Display wake request failed: \(result)")
        }
    }

    private func releaseDisplayWakeAssertion() {
        guard displayWakeAssertion != 0 else { return }
        IOPMAssertionRelease(displayWakeAssertion)
        displayWakeAssertion = 0
    }

    private func cancelPendingUnlock() {
        pendingUnlock?.cancel()
        pendingUnlock = nil
    }

    private func scheduleUnlock(at now: TimeInterval) {
        guard pendingUnlock == nil, session.canAttemptUnlock, profile.options.unlockOnApproach,
              accessibilityAllowed, credentialAccess == .available,
              let lockedSince = session.lockedSince, hasFreshNearbyDevice(at: now, lockedSince: lockedSince) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingUnlock = nil
            guard self.monitoringEnabled, self.central?.state == .poweredOn, self.desktopAvailable,
                  !self.editingPassword, !self.displaySleeping, self.profile.options.unlockOnApproach,
                  self.hasFreshNearbyDevice(at: ProcessInfo.processInfo.systemUptime, lockedSince: lockedSince),
                  AXIsProcessTrusted(), CGPreflightPostEventAccess(),
                  ScreenSession.isLocked == true, MacStatus.hasAwakeDisplay,
                  self.session.canAttemptUnlock else { return }
            guard let secret = UnlockCredential.read(),
                  let password = String(data: secret, encoding: .utf8), !password.isEmpty else {
                self.credentialAccess = Self.currentCredentialAccess
                self.error = "折昼无法读取已存密码。请在「蓝牙锁屏」中重新授权钥匙串。"
                self.log.error("Unlock credential is unavailable in the login keychain")
                return
            }
            guard ScreenSession.isLocked == true, MacStatus.hasAwakeDisplay,
                  self.session.consumeUnlockAttempt() else { return }
            ScreenSession.submit(password)
            self.log.notice("Submitted one unlock attempt after fresh nearby Bluetooth readings")
        }
        pendingUnlock = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.35, session.unlockUIReadyAt - now), execute: work)
    }

    func refreshNames() {
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        let labels = profile.devices.enumerated().map { index, id in
            let pair = paired.first { device in
                guard let address = device.addressString, let expected = profile.addresses[id] else { return false }
                return ProximityProfile.normalizedAddress(address) == expected
            }
            return ProximityDevice(
                id: id,
                name: profile.labels?[id] ?? pair?.name ?? names[id] ?? tr("蓝牙设备 %@", String(index + 1)),
                rssi: evidence[id]?.filteredRSSI
            )
        }
        if devices != labels { devices = labels }
    }

    private func updateDeviceSignals() {
        let updated = devices.map { device in
            var device = device
            device.rssi = evidence[device.id]?.filteredRSSI
            return device
        }
        if devices != updated { devices = updated }
    }

    @objc private func systemWillSleep() {
        systemSleeping = true
        refreshMonitoring()
    }

    @objc private func systemDidWake() {
        systemSleeping = false
        refreshMonitoring()
    }

    @objc private func displayDidSleep() {
        guard !displaySleeping else { return }
        displaySleeping = true
        if ScreenSession.isLocked == false { session.displaySleptWhileUnlocked() }
        // Require measurements gathered after display sleep, including when the phone did not leave.
        resetEvidence()
        if monitoringEnabled { log.notice("Display slept; waiting for fresh Bluetooth readings") }
    }

    @objc private func displayDidWake() {
        let wasSleeping = displaySleeping
        displaySleeping = false
        releaseDisplayWakeAssertion()
        let now = ProcessInfo.processInfo.systemUptime
        if ScreenSession.isLocked == true {
            cancelPendingUnlock()
            session.displayWokeWhileLocked(at: now, afterSleep: wasSleeping)
        }
        if monitoringEnabled {
            log.notice("Display woke; checking selected Bluetooth devices")
            if profile.options.useConnectedRSSI, central?.state == .poweredOn,
               !peripherals.values.contains(where: { $0.state == .connected }),
               evidence.values.allSatisfy({ $0.filteredRSSI == nil }) {
                // CoreBluetooth leaves a pending connect open indefinitely. Renew it on actual wake.
                log.notice("Restarting Bluetooth discovery on display wake without a signal")
                stopMonitoring()
                refreshMonitoring()
            } else {
                sampleConnectedPeripherals()
            }
        }
        updatePresence(now)
    }

    @objc private func screenDidLock() {
        updateDisplayAssertion()
        guard monitoringEnabled else { return }
        session.screenLocked(at: ProcessInfo.processInfo.systemUptime)
        log.notice("Screen locked; waiting for a new nearby Bluetooth reading")
        sampleConnectedPeripherals()
    }

    @objc private func screenDidUnlock() {
        cancelPendingUnlock()
        releaseDisplayWakeAssertion()
        session.unlocked(nearby: nearby)
        refreshPermissions()
        updateDisplayAssertion()
    }
}

private enum UnlockCredential {
    static var access: CredentialAccess {
        guard FoldDayReadKeychainWithoutPrompt(identity as CFDictionary, nil) != errSecItemNotFound else {
            return .missing
        }
        return read() == nil ? .authorizationRequired : .available
    }

    static func read(promptForAccess: Bool = false) -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let item: CFTypeRef?
        if promptForAccess {
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
            item = result
        } else {
            var result: Unmanaged<CFTypeRef>?
            guard FoldDayReadKeychainWithoutPrompt(query as CFDictionary, &result) == errSecSuccess else { return nil }
            item = result?.takeRetainedValue()
        }
        guard let data = item as? Data, !data.isEmpty else { return nil }
        return data
    }

    static func store(_ data: Data) -> Bool {
        let query = identity
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "FoldDay"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove() -> Bool {
        let status = SecItemDelete(identity as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.lidawake.proximity", kSecAttrAccount as String: NSUserName()]
    }
}

private enum ScreenSession {
    private static let login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LOCAL | RTLD_LAZY)

    static var isLocked: Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true,
              session["kCGSSessionUserIDKey"] as? UInt32 == getuid() else { return nil }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static func lock() -> Bool {
        guard isLocked == false, let login, let symbol = dlsym(login, "SACLockScreenImmediate") else { return false }
        let lock = unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
        return lock() == 0
    }

    static func submit(_ password: String) {
        guard isLocked == true, let source = CGEventSource(stateID: .hidSystemState) else { return }
        let characters = Array(password.utf16)
        for start in stride(from: 0, to: characters.count, by: 20) {
            let count = min(20, characters.count - start)
            let event = CGEvent(keyboardEventSource: source, virtualKey: 49, keyDown: true)
            characters.withUnsafeBufferPointer { buffer in
                event?.keyboardSetUnicodeString(stringLength: count, unicodeString: buffer.baseAddress?.advanced(by: start))
            }
            event?.post(tap: .cghidEventTap)
            CGEvent(keyboardEventSource: source, virtualKey: 49, keyDown: false)?.post(tap: .cghidEventTap)
        }
        CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)?.post(tap: .cghidEventTap)
    }
}
