import Foundation

struct ProximityOptions: Codable, Equatable {
    var enabled = false
    var unlockOnApproach = true
    var lockOnDeparture = true
    var keepDisplayAwake = false
    var wakeDisplay = true
    var unlockRSSI = -60
    var lockRSSI = -80
    var lockDelay = 5
    var signalTimeout = 60
    var unlockRequiresAll = false
    var lockRequiresAll = true
    var useConnectedRSSI = true
}

struct ProximityProfile: Codable, Equatable {
    var devices: [UUID] = []
    var addresses: [UUID: String] = [:]
    var labels: [UUID: String]?
    var options = ProximityOptions()

    @discardableResult
    mutating func add(_ id: UUID, label: String) -> Bool {
        guard !devices.contains(id) else { return false }
        devices.append(id)
        labels = (labels ?? [:]).merging([id: label]) { _, new in new }
        return true
    }

    mutating func remove(_ id: UUID) {
        devices.removeAll { $0 == id }
        labels?.removeValue(forKey: id)
        addresses.removeValue(forKey: id)
    }

    static func normalizedAddress(_ value: String) -> String {
        String(value.lowercased().filter { "0123456789abcdef".contains($0) })
    }
}

struct ProximitySession {
    private(set) var wasNearby = false
    private(set) var lockedSince: TimeInterval?
    private(set) var unlockUIReadyAt: TimeInterval = 0
    private var requestedWake = false
    private var submittedUnlock = false

    var canAttemptUnlock: Bool { lockedSince != nil && !submittedUnlock }

    mutating func sawNearby() { wasNearby = true }
    mutating func screenLocked(at now: TimeInterval) {
        guard lockedSince == nil else { return }
        lockedSince = now
        unlockUIReadyAt = now + 1.2
    }

    mutating func displayWokeWhileLocked(at now: TimeInterval, afterSleep: Bool) {
        screenLocked(at: now)
        if afterSleep { submittedUnlock = false }
        unlockUIReadyAt = now + 1.2
    }

    mutating func requestDisplayWake() -> Bool {
        guard !requestedWake else { return false }
        requestedWake = true
        return true
    }

    mutating func displaySleptWhileUnlocked() { requestedWake = false }

    mutating func requestedLock() {
        wasNearby = false
    }
    mutating func unlocked(nearby: Bool) {
        wasNearby = nearby
        lockedSince = nil
        requestedWake = false
        submittedUnlock = false
    }

    mutating func consumeUnlockAttempt() -> Bool {
        guard canAttemptUnlock else { return false }
        submittedUnlock = true
        return true
    }
}
