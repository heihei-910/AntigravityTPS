import AppKit
import Foundation

/// Energy-aware macOS scheduler cooperating with Window Occlusion (App Nap),
/// Timer Coalescing (`DispatchSourceTimer` leeway), Low Power Mode, and Thermal State.
/// Completely halts the 1 Hz UI clock when no window is visible on screen.
final class EnergyScheduler {
    private var pollTimer: DispatchSourceTimer?
    private var clockTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private let onPoll: () -> Void
    private let onClockTick: () -> Void

    private(set) var windowVisible = true
    private(set) var isBusy = false
    private(set) var isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private(set) var thermalState = ProcessInfo.processInfo.thermalState

    init(onPoll: @escaping () -> Void, onClockTick: @escaping () -> Void) {
        self.onPoll = onPoll
        self.onClockTick = onClockTick
        installSystemObservers()
        reconfigureClockTimer()
        reconfigurePollTimer()
    }

    deinit {
        pollTimer?.cancel()
        clockTimer?.cancel()
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func updateBusy(_ busy: Bool) {
        guard busy != isBusy else { return }
        isBusy = busy
        reconfigurePollTimer()
    }

    func updateWindowVisibility() {
        let visible = NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }
        guard visible != windowVisible else { return }
        windowVisible = visible
        reconfigureClockTimer()
        reconfigurePollTimer()
    }

    /// Computes coalesced poll interval based on activity, visibility, power & thermals.
    static func pollInterval(busy: Bool, visible: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState) -> (interval: Double, leeway: Double) {
        let base: Double
        if busy {
            base = visible ? 2.0 : 10.0
        } else {
            base = visible ? 15.0 : 60.0
        }
        var multiplier = 1.0
        if lowPower { multiplier *= 2.0 }
        switch thermal {
        case .serious: multiplier *= 1.5
        case .critical: multiplier *= 2.5
        default: break
        }
        let interval = base * multiplier
        return (interval, max(0.3, interval * 0.2))
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        let visibilityNames: [NSNotification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification
        ]
        for name in visibilityNames {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.updateWindowVisibility()
            })
        }
        observers.append(nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            self.reconfigurePollTimer()
            self.reconfigureClockTimer()
        })
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.thermalState = ProcessInfo.processInfo.thermalState
            self.reconfigurePollTimer()
        })
    }

    private func reconfigureClockTimer() {
        clockTimer?.cancel()
        clockTimer = nil
        // Completely suspend 1 Hz clock when window is occluded/minimized -> true App Nap!
        guard windowVisible else { return }
        let interval: Double = (isLowPower || thermalState == .critical) ? 2.0 : 1.0
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.onClockTick() }
        t.resume()
        clockTimer = t
    }

    private func reconfigurePollTimer() {
        pollTimer?.cancel()
        let spec = Self.pollInterval(busy: isBusy, visible: windowVisible, lowPower: isLowPower, thermal: thermalState)
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + spec.interval, repeating: spec.interval, leeway: .milliseconds(Int(spec.leeway * 1000)))
        t.setEventHandler { [weak self] in self?.onPoll() }
        t.resume()
        pollTimer = t
    }
}
