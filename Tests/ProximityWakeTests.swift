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

        // The phone never left. A sleeping display requires fresh samples.
        device.expireSignal()
        precondition(!device.isStablyClose(now: 2))
        device.observe(rssi: -63, now: 2, unlockRSSI: -85, lockRSSI: -85)
        precondition(!device.isStablyClose(now: 2))
        device.observe(rssi: -62, now: 3, unlockRSSI: -85, lockRSSI: -85)
        precondition(device.isStablyClose(now: 3))
        precondition(session.requestDisplayWake())
        precondition(!session.requestDisplayWake())
        precondition(!session.canAttemptUnlock)

        session.displayWokeWhileLocked()
        precondition(session.consumeUnlockAttempt())
        session.displayWokeWhileLocked()
        precondition(!session.consumeUnlockAttempt())
        session.unlocked(nearby: true)
        precondition(session.requestDisplayWake())
        precondition(!session.canAttemptUnlock)

        // An automatically locked screen can still unlock after a measured return.
        session.requestedLock(accepted: true)
        precondition(session.consumeUnlockAttempt())
        precondition(!session.consumeUnlockAttempt())

        print("Sparse iQOO signal, wake, freshness, and single unlock attempt passed.")
    }
}
