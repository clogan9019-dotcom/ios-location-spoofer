import Foundation
import Combine
import CoreLocation
import UIKit
import Darwin

final class KernelLocationManager: NSObject, ObservableObject {
    static let shared = KernelLocationManager()

    @Published var isConnected: Bool     = false
    @Published var status: String        = "Idle"
    @Published var progress: Double      = 0.0
    @Published var logs: [String]        = []
    @Published var isRunning: Bool       = false
    @Published var exploitReady: Bool    = false
    @Published var exploitError: String? = nil

    /// Non-nil when location simulation cannot run. Holds a user-facing
    /// explanation of which precondition is missing and how to fix it.
    @Published var simulationProblem: String? = nil
    /// The channel currently feeding locationd, or "None".
    @Published var simulationChannel: String = "None"

    @Published var t1szBootDisplay: String = "Auto"
    @Published var logFilePath: String   = ""

    private let kLastLat      = "spoofer_last_lat"
    private let kLastLon      = "spoofer_last_lon"
    private let kWasConnected = "spoofer_was_connected"
    private let kT1szOverride = "spoofer_t1sz_override"
    private let kLaraT1sz     = "lara.t1sz_boot"

    private var cancelRequested = false
    private var workItem: DispatchWorkItem?
    private let bgLocationManager = CLLocationManager()

    private var spoofLat: Double = 0
    private var spoofLon: Double = 0
    private var spoofTimer: DispatchSourceTimer?
    private let spoofQueue = DispatchQueue(label: "com.locationspoofer.spoof", qos: .userInitiated)
    private var didActivateSpoof = false
    private var lastTimerRestart: Date = .distantPast
    private let kTimerRestartInterval: Double = 5.0
    private var timerTickCount = 0

    private override init() {
        super.init()
        filelog_init()
        logFilePath = String(cString: filelog_path())
        loadT1szDisplay()
        logDeviceInfo()
        setupBackgroundLocation()
    }

    private func setupBackgroundLocation() {
        bgLocationManager.delegate = self
        bgLocationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        bgLocationManager.distanceFilter = kCLDistanceFilterNone
        bgLocationManager.allowsBackgroundLocationUpdates = true
        bgLocationManager.pausesLocationUpdatesAutomatically = false
        bgLocationManager.requestAlwaysAuthorization()
        bgLocationManager.startUpdatingLocation()
    }

    // MARK: - Device diagnostics

    private func logDeviceInfo() {
        let device = UIDevice.current
        flog("--- Device Info ---")
        flog("Model     : \(device.model)")
        flog("iOS       : \(device.systemVersion)")
        flog("Name      : \(device.name)")
        flog("t1sz cfg  : \(t1szBootDisplay)")
        flog("Log file  : \(logFilePath)")
        flog("-------------------")
        filelog_flush()
    }

    // MARK: - t1sz_boot

    private func loadT1szDisplay() {
        let stored = UserDefaults.standard.object(forKey: kT1szOverride) as? UInt64 ?? 0
        if stored != 0 {
            t1szBootDisplay = String(format: "0x%02X (manual)", stored)
        } else {
            let lara = UserDefaults.standard.object(forKey: kLaraT1sz) as? UInt64 ?? 0
            t1szBootDisplay = lara != 0
                ? String(format: "0x%02X (auto-detected)", lara)
                : "Auto (not yet resolved)"
        }
    }

    /// Main-thread helper for SwiftUI lifecycle callbacks.
    func loadT1szDisplayFromMain() {
        loadT1szDisplay()
    }

    @discardableResult
    func setT1szBootOverride(_ hexString: String) -> Bool {
        let cleaned = hexString.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        guard let value = UInt64(cleaned, radix: 16), value > 0 else { return false }
        UserDefaults.standard.set(value, forKey: kT1szOverride)
        UserDefaults.standard.set(value, forKey: kLaraT1sz)
        UserDefaults.standard.synchronize()
        t1szBootDisplay = String(format: "0x%02X (manual)", value)
        flog("t1sz_boot override set to 0x\(String(format: "%02X", value))")
        return true
    }

    func clearT1szBootOverride() {
        UserDefaults.standard.removeObject(forKey: kT1szOverride)
        UserDefaults.standard.removeObject(forKey: kLaraT1sz)
        UserDefaults.standard.synchronize()
        t1szBootDisplay = "Auto (not yet resolved)"
        flog("t1sz_boot override cleared — will auto-detect")
    }

    // MARK: - Logging helpers

    private func flog(_ msg: String) {
        filelog(msg)
        appendLog(msg)
    }

    func appendLog(_ msg: String) {
        DispatchQueue.main.async { self.logs.append(msg) }
    }

    func clearLogs() {
        logs = []
        filelog_clear()
        filelog_init()
        logFilePath = String(cString: filelog_path())
        flog("Log cleared by user")
    }

    // MARK: - Exploit runner

    func runExploit(completion: ((Bool) -> Void)? = nil) {
        guard !isRunning else { flog("runExploit: already running, ignoring"); return }

        DispatchQueue.main.async {
            self.isRunning       = true
            self.exploitReady    = false
            self.exploitError    = nil
            self.progress        = 0.0
            self.status          = "Starting exploit..."
            self.cancelRequested = false
        }

        let override = UserDefaults.standard.object(forKey: kT1szOverride) as? UInt64 ?? 0
        if override != 0 {
            UserDefaults.standard.set(override, forKey: kLaraT1sz)
            flog(String(format: "runExploit: applying t1sz_boot override 0x%02X", override))
        } else {
            flog("runExploit: using auto t1sz_boot")
        }

        flog("runExploit: setting log/progress callbacks")
        ds_set_log_callback { msg in
            guard let msg else { return }
            let s = String(cString: msg)
            filelog(("[ds_run] " + s))
            KernelLocationManager.shared.appendLog(s)
            DispatchQueue.main.async { KernelLocationManager.shared.status = s }
        }
        ds_set_progress_callback { pct in
            let p = Double(pct)
            filelog(String(format: "[ds_run] progress: %.1f%%", p * 100))
            DispatchQueue.main.async { KernelLocationManager.shared.progress = p }
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }

            if self.cancelRequested {
                self.flog("runExploit: cancelled before start")
                DispatchQueue.main.async { self.isRunning = false; self.status = "Cancelled"; self.progress = 0 }
                completion?(false); return
            }

            self.flog("runExploit: calling ds_run_safe()...")
            filelog_flush()

            let ret = ds_run_safe()

            // No offset table for this iOS build: a refusal, not a crash, and it
            // carries a precise reason that must reach the user.
            if ret == KEXPLOIT_UNSUPPORTED_IOS {
                let err = String(cString: offsets_init_error())
                self.flog("UNSUPPORTED: \(err)")
                filelog_flush()
                LogUploader.shared.uploadLog()
                DispatchQueue.main.async {
                    self.isRunning = false; self.exploitError = err
                    self.status = "Unsupported iOS build"; self.progress = 0
                }
                completion?(false); return
            }

            if ret < 0 {
                let sigName = String(cString: ds_run_safe_signal_name())
                let err = "Exploit crashed — caught \(sigName)"
                self.flog("CRASH: \(err)")
                filelog_flush()
                LogUploader.shared.uploadLog()
                DispatchQueue.main.async {
                    self.isRunning = false; self.exploitError = err
                    self.status = err; self.progress = 0
                }
                completion?(false); return
            }

            if self.cancelRequested {
                self.flog("runExploit: cancelled after ds_run")
                DispatchQueue.main.async { self.isRunning = false; self.status = "Stopped"; self.progress = 0 }
                completion?(false); return
            }

            let resolvedT1sz = UserDefaults.standard.object(forKey: "lara.t1sz_boot") as? UInt64 ?? 0
            self.flog(String(format: "runExploit: ds_run_safe() returned %d, ds_is_ready=%@, resolved_t1sz=0x%02X",
                             ret, ds_is_ready() ? "YES" : "NO", resolvedT1sz))

            guard ret == 0, ds_is_ready() else {
                let err = "Exploit failed (code \(ret))"
                self.flog("ERROR: \(err)")
                filelog_flush()
                LogUploader.shared.uploadLog()
                DispatchQueue.main.async {
                    self.isRunning = false; self.exploitError = err
                    self.status = err; self.progress = 0
                }
                completion?(false); return
            }

            self.flog("Kernel R/W acquired — initialising VFS...")
            DispatchQueue.main.async { self.status = "Kernel R/W ready — initialising VFS..." }

            let vfsRet = vfs_init()
            let vfsReady = vfs_isready()
            self.flog("vfs_init() = \(vfsRet), vfs_isready() = \(vfsReady)")
            filelog_flush()

            guard vfsRet == 0 || vfsReady else {
                let err = "VFS init failed (\(vfsRet))"
                self.flog("ERROR: \(err)")
                LogUploader.shared.uploadLog()
                DispatchQueue.main.async {
                    self.isRunning = false; self.exploitError = err
                    self.status = err; self.progress = 0
                }
                completion?(false); return
            }

            self.flog("Escaping sandbox...")
            DispatchQueue.main.async { self.status = "Escaping sandbox..." }
            sbx_setlogcallback({ (msg: UnsafePointer<CChar>?) -> Void in
                guard let msg else { return }
                let s = String(cString: msg)
                filelog("[sbx] " + s)
                KernelLocationManager.shared.appendLog("[sbx] " + s)
            })
            let selfProc = ds_get_our_proc()
            let sbxRet = sbx_escape(selfProc)
            self.flog("sbx_escape() = \(sbxRet == 0 ? "ok — sandbox removed" : "failed (\(sbxRet))")")
            filelog_flush()

            self.flog("All systems ready — exploit complete")
            filelog_flush()

            LogUploader.shared.startAutoUpload()
            LogUploader.shared.uploadLog()

            DispatchQueue.main.async {
                self.isRunning = false; self.exploitReady = true
                self.progress = 1.0; self.status = "Kernel ready"
                UserDefaults.standard.synchronize()
                self.loadT1szDisplay()
                self.flog("t1sz after exploit: \(self.t1szBootDisplay)")
            }
            completion?(true)
        }

        workItem = item
        DispatchQueue.global(qos: .userInitiated).async(execute: item)
    }

    func cancelExploit() {
        flog("cancelExploit: force-stop requested")
        cancelRequested = true
        workItem?.cancel()
        DispatchQueue.main.async { self.isRunning = false; self.status = "Stopped by user"; self.progress = 0 }
    }

    // MARK: - Location spoofing

    func connect(lat: Double, lon: Double) {
        UserDefaults.standard.set(lat,  forKey: kLastLat)
        UserDefaults.standard.set(lon,  forKey: kLastLon)
        UserDefaults.standard.set(true, forKey: kWasConnected)

        spoofLat = lat
        spoofLon = lon

        if exploitReady {
            flog("connect: kernel ready — activating spoof immediately")
            spoofQueue.async { self.activateSpoof(lat: lat, lon: lon) }
        } else {
            flog("connect: kernel not ready, running exploit first")
            runExploit { [weak self] success in
                guard let self, success else { return }
                self.applySpoof(lat: lat, lon: lon)
            }
        }
    }

    func applySpoof(lat: Double, lon: Double) {
        UserDefaults.standard.set(lat,  forKey: kLastLat)
        UserDefaults.standard.set(lon,  forKey: kLastLon)
        UserDefaults.standard.set(true, forKey: kWasConnected)
        flog(String(format: "applySpoof: %.5f, %.5f", lat, lon))
        spoofLat = lat
        spoofLon = lon
        spoofQueue.async { self.activateSpoof(lat: lat, lon: lon) }
    }

    func updateLocation(lat: Double, lon: Double) {
        guard isConnected else { return }
        UserDefaults.standard.set(lat, forKey: kLastLat)
        UserDefaults.standard.set(lon, forKey: kLastLon)
        let changed = abs(lat - spoofLat) > 0.00001 || abs(lon - spoofLon) > 0.00001
        spoofLat = lat
        spoofLon = lon
        if changed {
            spoofQueue.async { self.activateSpoof(lat: lat, lon: lon) }
        }
    }

    func disconnect() {
        flog("disconnect: stopping simulation")
        stopSpoofTimer()

        let ret = simlocation_clear()
        flog("disconnect: simlocation_clear() = \(ret) (\(String(cString: simlocation_result_name(ret))))")

        LogUploader.shared.stopAutoUpload()
        didActivateSpoof = false

        isConnected = false
        simulationChannel = "None"
        simulationProblem = nil
        status = "Disconnected"
        UserDefaults.standard.set(false, forKey: kWasConnected)
        filelog_flush()
        LogUploader.shared.uploadLog()
    }

    // MARK: - Continuous spoof timer

    private let kSpoofInterval: Double = 3.0

    private func startSpoofTimer() {
        stopSpoofTimer()
        let timer = DispatchSource.makeTimerSource(queue: spoofQueue)
        timer.schedule(deadline: .now() + kSpoofInterval,
                       repeating: kSpoofInterval,
                       leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.isConnected else { return }
            self.timerTickCount += 1
            let tick = self.timerTickCount

            // Re-assert the simulated fix. locationd keeps serving the last fix
            // it was given, so this is a keep-alive and drift correction.
            let ret = simlocation_set(self.spoofLat, self.spoofLon)
            if ret == SIMLOC_OK {
                if tick % 20 == 1 {
                    filelog(String(format: "[tick %d] simulation alive (%.6f, %.6f)",
                                   tick, self.spoofLat, self.spoofLon))
                }
                return
            }

            // The session dropped. Try exactly one clean reconnect, then report
            // the real reason instead of silently pretending to still spoof.
            filelog(String(format: "[tick %d] simlocation_set=%d (%@) — reconnecting",
                           tick, ret, String(cString: simlocation_result_name(ret))))
            _ = simlocation_clear()
            if simlocation_set(self.spoofLat, self.spoofLon) == SIMLOC_OK { return }

            let reason = String(cString: simlocation_last_error())
            filelog(String(format: "[tick %d] reconnect failed: %@", tick, reason))
            self.failSimulation(reason: reason)
        }
        timer.resume()
        spoofTimer = timer
        flog("spoofTimer: started (interval \(Int(kSpoofInterval))s)")
    }

    private func stopSpoofTimer() {
        spoofTimer?.cancel()
        spoofTimer = nil
    }

    // MARK: - Core spoof activation

    /// Push the target coordinates to locationd.
    ///
    /// This is the only thing the app does to change the reported position. It
    /// drives `com.apple.dt.simulatelocation`, the same service Xcode and
    /// idevicesetlocation use, because that is the only mechanism that makes
    /// CoreLocation serve a fix which is not the real one.
    ///
    /// Deliberately absent, and not to be reintroduced:
    ///   • writing com.apple.locationd.plist — no such simulation preference
    ///     exists, and overwriting it destroys the user's real settings;
    ///   • scanning locationd's memory for coordinate-shaped doubles — it
    ///     corrupts unrelated state and is discarded on the next update;
    ///   • killing locationd — destroys whatever was patched and degrades real
    ///     tracking for everything else on the device.
    private func activateSpoof(lat: Double, lon: Double) {
        flog(String(format: "activateSpoof: %.5f, %.5f", lat, lon))

        guard exploitReady, ds_is_ready() else {
            failActivation("""
            Kernel access is not ready, so the app cannot reach lockdownd from inside its sandbox.

            Run the exploit on the Exploit tab first, then try the spoof again.
            """)
            return
        }

        let probe = probeSimulationChannel()
        flog(String(format: "activateSpoof: lockdown=%d DTServiceHub=%d DDI=%d kernel=%d",
                    probe.lockdown_reachable, probe.dservicehub_running,
                    probe.ddi_mounted, probe.kernel_ready))

        let ret = simlocation_set(lat, lon)
        if ret == SIMLOC_OK {
            didActivateSpoof = true
            startSpoofTimer()
            DispatchQueue.main.async {
                self.simulationChannel = "com.apple.dt.simulatelocation"
                self.simulationProblem = nil
                self.isConnected = true
                self.status = String(format: "Spoofing %.5f, %.5f", lat, lon)
            }
            flog("activateSpoof: session open — locationd is being fed a simulated fix")
            filelog_flush()
            return
        }

        let reason = String(cString: simlocation_last_error())
        flog(String(format: "activateSpoof: simlocation_set failed %d (%@)",
                    ret, String(cString: simlocation_result_name(ret))))
        failActivation(reason + "\n\n" + advice(for: ret, probe: probe))
    }

    /// Called when a live session dies. Reports it instead of coasting.
    private func failSimulation(reason: String) {
        stopSpoofTimer()
        didActivateSpoof = false
        DispatchQueue.main.async {
            self.isConnected = false
            self.simulationChannel = "None"
            self.status = "Simulation stopped"
            self.simulationProblem = reason
        }
        flog("simulation stopped: \(reason)")
        filelog_flush()
        LogUploader.shared.uploadLog()
    }

    /// Called when the spoof never started. Never leaves a stale "connected".
    private func failActivation(_ message: String) {
        stopSpoofTimer()
        didActivateSpoof = false
        DispatchQueue.main.async {
            self.isConnected = false
            self.simulationChannel = "None"
            self.status = "Not spoofing"
            self.simulationProblem = message
        }
        filelog_flush()
        LogUploader.shared.uploadLog()
    }

    private func probeSimulationChannel() -> simloc_probe_t {
        var p = simloc_probe_t()
        simlocation_probe(&p)
        return p
    }

    /// Turn a failure code into instructions rather than a mystery.
    private func advice(for code: Int32, probe: simloc_probe_t) -> String {
        switch code {
        case SIMLOC_ERR_SERVICE_UNAVAILABLE:
            if probe.ddi_mounted == 0 && probe.dservicehub_running == 0 {
                return """
                iOS has not registered com.apple.dt.simulatelocation, because no Developer Disk Image is mounted on this iPhone. That service is what makes CoreLocation report a simulated position, and nothing else can substitute for it.

                Mount it once from a Mac with Xcode:
                  1. Connect this iPhone and open Xcode.
                  2. Window ▸ Devices and Simulators, select the iPhone.
                  3. Wait for "Preparing device for development" to finish.
                  4. Keep the cable in, then press the Spoof toggle here.

                After that the image stays mounted until the iPhone restarts, so later spoofs need no Mac.
                """
            }
            return """
            lockdownd is reachable but refused to start com.apple.dt.simulatelocation.

            Check Settings ▸ Privacy & Security ▸ Developer Mode is on. If it is, the mounted Developer Disk Image does not match this iOS build — mount it again from Xcode on a Mac.
            """

        case SIMLOC_ERR_NO_LOCKDOWN:
            return """
            lockdownd is not reachable, so the sandbox escape did not take effect. Re-run the exploit on the Exploit tab and check the log for the sbx_escape() line.
            """

        case SIMLOC_ERR_HANDSHAKE:
            return "Something answered on the lockdownd socket but it was not lockdownd. Reboot the iPhone and try again."

        case SIMLOC_ERR_SERVICE_CONNECT:
            return "lockdownd started the simulation service but nothing was listening on its port. Reboot the iPhone and re-mount the Developer Disk Image."

        case SIMLOC_ERR_SEND:
            return "The simulation service accepted the connection but not the coordinates. Reboot the iPhone and try again."

        default:
            return "Unexpected failure from the simulation service (code \(code))."
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension KernelLocationManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedAlways ||
            manager.authorizationStatus == .authorizedWhenInUse {
            manager.startUpdatingLocation()
        }
    }
    func locationManager(_: CLLocationManager, didUpdateLocations _: [CLLocation]) {}
    func locationManager(_: CLLocationManager, didFailWithError _: Error) {}
}
