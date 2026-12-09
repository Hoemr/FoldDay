import Foundation

@main
enum ProximityWakeTests {
    static func main() {
        precondition(MacStatus(lidClosed: false, onBattery: true, batteryPercent: 80,
                               hasExternalDisplay: false).desktopAvailable)
        precondition(MacStatus(lidClosed: true, onBattery: false, batteryPercent: 80,
                               hasExternalDisplay: true).desktopAvailable)
        precondition(!MacStatus(lidClosed: true, onBattery: false, batteryPercent: 80,
                                hasExternalDisplay: false).desktopAvailable)

        // The paired iQOO advertised in short bursts 8–11 seconds apart.
        var sparse = ProximityEvidence()
        sparse.observe(rssi: -68, now: 0, unlockRSSI: -85, lockRSSI: -85)
        precondition(!sparse.isStablyClose(now: 0))
        sparse.observe(rssi: -71, now: 8.187, unlockRSSI: -85, lockRSSI: -85)
        precondition(sparse.isStablyClose(now: 8.187))
        sparse.observe(rssi: -71, now: 8.188, unlockRSSI: -85, lockRSSI: -85)
        precondition(sparse.isStablyClose(now: 8.538))
        precondition(!sparse.isStablyClose(now: 13.3))
        sparse.observe(rssi: -70, now: 19.414, unlockRSSI: -85, lockRSSI: -85)
        precondition(sparse.isStablyClose(now: 19.414))
        sparse.observe(rssi: -92, now: 20, unlockRSSI: -85, lockRSSI: -85)
        precondition(!sparse.isStablyClose(now: 20))
        sparse.observe(rssi: -70, now: 27, unlockRSSI: -85, lockRSSI: -85)
        precondition(!sparse.isStablyClose(now: 27))
        sparse.observe(rssi: -70, now: 43, unlockRSSI: -85, lockRSSI: -85)
        precondition(!sparse.isStablyClose(now: 43))
        sparse.expireSignal()
        sparse.observe(rssi: -70, now: 50, unlockRSSI: -85, lockRSSI: -85)
        precondition(!sparse.isStablyClose(now: 50))

        var device = ProximityEvidence()
        device.observe(rssi: -59, now: 0, unlockRSSI: -85, lockRSSI: -85)
        device.observe(rssi: -59, now: 1, unlockRSSI: -85, lockRSSI: -85)
        precondition(device.isStablyClose(now: 1))

        var session = ProximitySession()
        session.sawNearby()
        precondition(!session.canAttemptUnlock)

        // Manual lock while the display and nearby phone both stay on.
        session.screenLocked(at: 1.5)
        precondition(session.canAttemptUnlock)
        precondition(session.unlockUIReadyAt >= 2.7)
        precondition(!device.confirmsUnlock(now: 1.5, lockedSince: 1.5, unlockRSSI: -85))
        device.observe(rssi: -60, now: 2, unlockRSSI: -85, lockRSSI: -85)
        precondition(device.confirmsUnlock(now: 2.7, lockedSince: 1.5, unlockRSSI: -85))
        device.observe(rssi: -93, now: 2.8, unlockRSSI: -85, lockRSSI: -85)
        precondition(!device.confirmsUnlock(now: 2.8, lockedSince: 1.5, unlockRSSI: -85))
        precondition(session.consumeUnlockAttempt())
        session.screenLocked(at: 3)
        precondition(!session.consumeUnlockAttempt())
        session.unlocked(nearby: true)

        // The phone never left. A sleeping display requires fresh samples.
        device.expireSignal()
        precondition(!device.isStablyClose(now: 4))
        device.observe(rssi: -63, now: 4, unlockRSSI: -85, lockRSSI: -85)
        precondition(!device.isStablyClose(now: 4))
        device.observe(rssi: -62, now: 5, unlockRSSI: -85, lockRSSI: -85)
        precondition(device.isStablyClose(now: 5))
        precondition(session.requestDisplayWake())
        precondition(!session.requestDisplayWake())
        precondition(!session.canAttemptUnlock)

        session.displayWokeWhileLocked(at: 5, afterSleep: true)
        precondition(session.unlockUIReadyAt == 6.2)
        precondition(session.consumeUnlockAttempt())
        session.displayWokeWhileLocked(at: 7, afterSleep: false)
        precondition(!session.consumeUnlockAttempt())
        // An earlier attempt left the same lock session active. A genuine new
        // wake may try once more, but a duplicate wake notification cannot rearm it.
        session.displayWokeWhileLocked(at: 12, afterSleep: true)
        precondition(session.lockedSince == 5)
        precondition(session.unlockUIReadyAt == 13.2)
        precondition(session.consumeUnlockAttempt())
        session.displayWokeWhileLocked(at: 13, afterSleep: false)
        precondition(!session.consumeUnlockAttempt())
        session.unlocked(nearby: true)
        precondition(session.requestDisplayWake())
        precondition(!session.canAttemptUnlock)

        // An automatically locked screen can still unlock after a measured return.
        session.requestedLock()
        session.screenLocked(at: 8)
        precondition(session.consumeUnlockAttempt())
        precondition(!session.consumeUnlockAttempt())

        print("Manual lock, post-lock signal, sparse signal and one unlock attempt per real wake passed.")
    }
}
