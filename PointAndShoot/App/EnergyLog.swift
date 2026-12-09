import UIKit

/// Battery and heat while the camera is open, every two minutes, with what was running, so a
/// drain can be pinned on a feature instead of guessed (the owner: "i think stacked or maybe
/// the exposure hold and flash kills my battery"). One Diagnostics line per interval:
/// battery %, the change since the last line, the rate per hour, charging, thermal state,
/// Low Power Mode, and the features that cost power continuously.
@MainActor
final class EnergyLog {
    static let shared = EnergyLog()
    static let interval: TimeInterval = 120

    private var timer: Timer?
    private var last: (level: Float, date: Date)?
    private var features: () -> String = { "" }

    /// Starts logging (idempotent). `features` describes what's on, read at each line.
    func start(features: @escaping () -> String) {
        self.features = features
        guard timer == nil else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        last = nil
        log(reason: "camera open")
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.log(reason: nil) }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        guard timer != nil else { return }
        log(reason: "camera closed")
        timer?.invalidate()
        timer = nil
        UIDevice.current.isBatteryMonitoringEnabled = false
    }

    private func log(reason: String?) {
        let level = UIDevice.current.batteryLevel        // −1 when unknown (simulator)
        let now = Date()
        var line = level >= 0 ? String(format: "battery %.0f%%", level * 100) : "battery unknown"
        if level >= 0, let last, last.level >= 0 {
            let minutes = now.timeIntervalSince(last.date) / 60
            let drop = Double(last.level - level) * 100
            line += String(format: " (%+.0f%% in %.0f min", -drop, minutes)
            if minutes >= 1 { line += String(format: ", %.0f%%/h", drop / minutes * 60) }
            line += ")"
        }
        last = (level, now)
        switch UIDevice.current.batteryState {
        case .charging: line += ", charging"
        case .full: line += ", full"
        default: break
        }
        line += ", thermal " + Self.name(ProcessInfo.processInfo.thermalState)
        if ProcessInfo.processInfo.isLowPowerModeEnabled { line += ", Low Power Mode" }
        let on = features()
        if !on.isEmpty { line += " · " + on }
        if let reason { line += " · " + reason }
        Diag.log(.app, "energy: " + line)
    }

    static func name(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "?"
        }
    }

    /// What costs power continuously while the camera is open.
    static func describe(_ s: CameraSettings, sessionRunning: Bool) -> String {
        var on: [String] = [sessionRunning ? "camera on" : "camera paused"]
        on.append("look \(s.activeLook ?? "none")")
        if s.allLenses { on.append("all lenses (3 cameras)") }
        if s.rawStack { on.append("stacked RAW ×\(s.rawStackFrames)") }
        if s.exposureWarnings { on.append("exposure warnings") }
        if s.showHistogram { on.append("histogram") }
        if s.zebras { on.append("zebras") }
        if s.saveLocation { on.append("GPS") }
        if s.plainLiveView { on.append("plain live view") }
        return on.joined(separator: ", ")
    }
}
