import Cocoa
import Photos
import SwiftUI

// MARK: - Data Models

struct OffloadStatus: Codable {
    let timestamp: String
    let ssd_mounted: Bool
    let ssd_volume: String
    let backup_root: String
    let ssd_total_gb: Double
    let ssd_free_gb: Double
    let mac_total_gb: Double
    let mac_free_gb: Double
    let mac_used_pct: Double
    let power_source: String
    let last_icloud_sync: String?
    let photos_total_active: Int
    let photos_local_count: Int
    let photos_local_gb: Double
    let photos_cloud_only_count: Int
    let photos_cloud_only_gb: Double
    let archived_count: Int
    let archived_gb: Double
    let ready_to_transfer_count: Int
    let ready_to_transfer_gb: Double
    let ready_to_clear_count: Int
    let ready_to_clear_gb: Double
    let recently_deleted_count: Int?
    let recently_deleted_gb: Double?
}

struct ClearableItem: Codable {
    let uuid: String
    let local_identifier: String
    let file_size: Int
    let rel_dest_path: String
}

struct ClearableResponse: Codable {
    let ok: Bool
    let error: String?
    let count: Int?
    let total_bytes: Int?
    let total_gb: Double?
    let failed_qa_skipped: Int?
    let items: [ClearableItem]?
}

struct MissingCloudItem: Codable {
    let uuid: String
    let cloud_guid: String
    let local_identifier: String
    let original_filename: String
    let rel_dir: String
    let base: String
    let ext: String
    let media_kind: Int
    let date_created_unix: Double
    let estimated_size: Int
}

struct MissingCloudResponse: Codable {
    let ok: Bool
    let error: String?
    let count: Int?
    let total_bytes: Int?
    let total_gb: Double?
    let skipped_already_on_ssd: Int?
    let skipped_already_local: Int?
    let items: [MissingCloudItem]?
}

// MARK: - Guided Journey State

enum WizardPhase: Int {
    case check = 1
    case decide = 2
    case running = 3
    case done = 4
}

enum StepState: Equatable {
    case pending
    case active
    case success(String)
    case skipped(String)
    case failed(String)
}

struct JourneyStep: Identifiable {
    let id: String
    let title: String
    var state: StepState
}

// MARK: - Controller / ViewModel

@MainActor
final class OffloadManager: ObservableObject {
    static let shared = OffloadManager()

    // Core status
    @Published var status: OffloadStatus?
    @Published var phase: WizardPhase = .check
    @Published var isChecking: Bool = false
    @Published var isBusy: Bool = false

    // User decision on Step 2
    @Published var alsoDownloadMissingCloud: Bool = false
    @Published var alsoFreeInternalSpace: Bool = true
    @Published var cancelRequested: Bool = false
    @Published var autoTransferOnMount: Bool {
        didSet {
            UserDefaults.standard.set(autoTransferOnMount, forKey: "autoTransferOnMount")
        }
    }
    @Published var alwaysOnTop: Bool = false

    // Step 3 live journey tracking
    @Published var journeySteps: [JourneyStep] = []
    @Published var progressPct: Double = 0.0
    @Published var liveDetail: String = ""
    @Published var currentFileName: String = ""
    @Published var currentFilePct: Double = 0.0
    @Published var dlCurrentIndex: Int = 0
    @Published var dlTotalItems: Int = 0
    @Published var dlBytesDone: Int64 = 0
    @Published var dlBytesTotal: Int64 = 0
    @Published var activityLog: [String] = []
    @Published var elapsedSeconds: Int = 0
    @Published var lastError: String?

    // Step 4 summary
    @Published var summaryCopiedCount: Int = 0
    @Published var summaryCopiedGB: Double = 0.0
    @Published var summaryDuplicatesSkipped: Int = 0
    @Published var summaryVerifiedCount: Int = 0
    @Published var summaryVerifiedGB: Double = 0.0
    @Published var summaryClearedCount: Int = 0
    @Published var summaryClearedGB: Double = 0.0
    @Published var summaryDidMoveToRecentlyDeleted: Bool = false
    @Published var summaryNote: String = ""

    var onBadgeUpdate: ((String, Bool) -> Void)?
    var onAlwaysOnTopChanged: ((Bool) -> Void)?

    private let pythonPath: String = {
        let candidates = [
            "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3",
            "/usr/bin/python3",
            "/opt/homebrew/bin/python3"
        ]
        for p in candidates where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return "/usr/bin/python3"
    }()

    private let engineScript = NSHomeDirectory() + "/PhotoOffload/photo_offload_engine.py"
    private var pollTimer: Timer?
    private var elapsedTimer: Timer?

    private func startElapsedTimer() {
        elapsedSeconds = 0
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isBusy else { return }
                self.elapsedSeconds += 1
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func logActivity(_ msg: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(msg)"
        activityLog.append(line)
        if activityLog.count > 6 {
            activityLog.removeFirst(activityLog.count - 6)
        }
        liveDetail = msg
    }

    private init() {
        self.autoTransferOnMount = UserDefaults.standard.bool(forKey: "autoTransferOnMount")
        setupVolumeNotifications()
        startPolling()
        // Initial silent check so disk/SSD card is populated on Step 1
        runCheck(advanceToDecide: false)
    }

    private func setupVolumeNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let path = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path ?? ""
            Task { @MainActor in
                self.runCheck(advanceToDecide: false, triggerAutoIfMounted: path.contains("ExternalSSD"))
            }
        }
        nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                if !self.isBusy {
                    self.runCheck(advanceToDecide: false)
                }
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, !self.isBusy, !self.isChecking else { return }
                self.runCheck(advanceToDecide: false)
            }
        }
    }

    func toggleAlwaysOnTop() {
        alwaysOnTop.toggle()
        onAlwaysOnTopChanged?(alwaysOnTop)
    }

    func resetToCheck() {
        guard !isBusy else { return }
        lastError = nil
        phase = .check
        runCheck(advanceToDecide: false)
    }

    // MARK: - Step 1: Analyze Photos & Disks

    func runCheck(advanceToDecide: Bool, triggerAutoIfMounted: Bool = false) {
        guard !isChecking else { return }
        isChecking = true
        if advanceToDecide {
            lastError = nil
            liveDetail = "Analyzing Mac Photos library, iCloud queue, and External SSD..."
        }

        let py = pythonPath
        let script = engineScript

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.runCommandSync(executable: py, arguments: [script, "status", "--json"])
            DispatchQueue.main.async {
                self.isChecking = false
                guard result.exitCode == 0,
                      let data = result.stdout.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode(OffloadStatus.self, from: data)
                else {
                    let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.lastError = detail.isEmpty ? "Unable to analyze Photos/SSD (exit \(result.exitCode))" : detail
                    self.onBadgeUpdate?(" !", false)
                    return
                }
                self.status = parsed
                self.lastError = nil
                self.updateMenuBarBadge(for: parsed)

                if advanceToDecide {
                    // Default checkboxes sensibly:
                    // - Free internal space checked when Mac has SSD-verified items ready to free
                    // - Selective iCloud download checked by default only if Mac has >= 20 GB free
                    self.alsoFreeInternalSpace = (parsed.ready_to_clear_count > 0 || parsed.ready_to_transfer_count > 0)
                    self.alsoDownloadMissingCloud = (parsed.photos_cloud_only_count > 0 && parsed.mac_free_gb >= 20.0)
                    self.phase = .decide
                }

                if triggerAutoIfMounted && parsed.ssd_mounted && parsed.ready_to_transfer_count > 0 && !self.isBusy {
                    if self.autoTransferOnMount {
                        self.alsoFreeInternalSpace = false
                        self.startGuidedProcess()
                    } else {
                        self.postNotification(
                            title: "External SSD Connected",
                            body: "\(parsed.ready_to_transfer_count) new photos (\(String(format: "%.1f", parsed.ready_to_transfer_gb)) GB) ready to back up."
                        )
                    }
                }
            }
        }
    }

    private func updateMenuBarBadge(for st: OffloadStatus) {
        let badge: String
        if !st.ssd_mounted {
            badge = st.ready_to_transfer_count > 0 ? " \(st.ready_to_transfer_count)" : ""
        } else if st.ready_to_transfer_count > 0 {
            badge = " \(st.ready_to_transfer_count)"
        } else {
            badge = " ✓"
        }
        onBadgeUpdate?(badge, st.ssd_mounted)
    }

    func requestStop() {
        cancelRequested = true
        liveDetail = "Stopping cleanly after current file finishes..."
    }

    // MARK: - Step 3: Execute Guided Process Journey

    func startGuidedProcess() {
        guard !isBusy else { return }
        guard let st = status else {
            runCheck(advanceToDecide: true)
            return
        }
        guard st.ssd_mounted else {
            lastError = "External SSD is not connected. Plug it in and click Re-check."
            return
        }

        let wantCloudFetch = alsoDownloadMissingCloud && st.photos_cloud_only_count > 0
        let wantDelete = alsoFreeInternalSpace
        isBusy = true
        cancelRequested = false
        lastError = nil
        activityLog = []
        currentFileName = ""
        currentFilePct = 0
        dlCurrentIndex = 0
        dlTotalItems = 0
        dlBytesDone = 0
        dlBytesTotal = 0
        startElapsedTimer()
        progressPct = 5
        summaryCopiedCount = 0
        summaryCopiedGB = 0
        summaryDuplicatesSkipped = 0
        summaryVerifiedCount = 0
        summaryVerifiedGB = 0
        summaryClearedCount = 0
        summaryClearedGB = 0
        summaryDidMoveToRecentlyDeleted = false
        summaryNote = ""

        var steps: [JourneyStep] = [
            JourneyStep(id: "ssd", title: "1. Verify External SSD connection & space", state: .active),
            JourneyStep(id: "copy", title: "2. Copy local Mac photos to External SSD (0 duplicates)", state: .pending),
        ]
        if wantCloudFetch {
            steps.append(
                JourneyStep(
                    id: "cloud",
                    title: "3. Download missing photos from iCloud → SSD (skips SSD-archived)",
                    state: .pending
                )
            )
            steps.append(JourneyStep(id: "verify", title: "4. Confirm all files are ready & intact on SSD", state: .pending))
            steps.append(
                JourneyStep(
                    id: "clear",
                    title: wantDelete
                        ? "5. Move verified photos to Photos → Recently Deleted"
                        : "5. Keep internal Mac photos (not selected)",
                    state: wantDelete ? .pending : .skipped("Skipped — checkbox unchecked")
                )
            )
        } else {
            steps.append(JourneyStep(id: "verify", title: "3. Confirm all files are ready & intact on SSD", state: .pending))
            steps.append(
                JourneyStep(
                    id: "clear",
                    title: wantDelete
                        ? "4. Move verified photos to Photos → Recently Deleted"
                        : "4. Keep internal Mac photos (not selected)",
                    state: wantDelete ? .pending : .skipped("Skipped — checkbox unchecked")
                )
            )
        }
        journeySteps = steps

        phase = .running
        logActivity("Checking External SSD health and free space...")

        // Stage 1: Confirm SSD + refresh latest status
        let py = pythonPath
        let script = engineScript
        DispatchQueue.global(qos: .userInitiated).async {
            let checkRes = Self.runCommandSync(executable: py, arguments: [script, "status", "--json"])
            DispatchQueue.main.async {
                guard checkRes.exitCode == 0,
                      let data = checkRes.stdout.data(using: .utf8),
                      let fresh = try? JSONDecoder().decode(OffloadStatus.self, from: data),
                      fresh.ssd_mounted
                else {
                    self.failStep(id: "ssd", reason: "External SSD is not mounted or unreadable.")
                    self.finishWithFailure("Process stopped safely before copying or deleting anything.")
                    return
                }
                self.status = fresh
                self.setStep(id: "ssd", state: .success("Connected (\(String(format: "%.1f", fresh.ssd_free_gb)) GB free)"))
                self.progressPct = 15
                self.runStage2Copy(freshStatus: fresh, wantCloudFetch: wantCloudFetch, wantDelete: wantDelete)
            }
        }
    }

    private func runStage2Copy(freshStatus: OffloadStatus, wantCloudFetch: Bool, wantDelete: Bool) {
        if freshStatus.ready_to_transfer_count == 0 {
            setStep(id: "copy", state: .skipped("All \(freshStatus.photos_local_count) local photos are already on SSD"))
            summaryDuplicatesSkipped = freshStatus.photos_local_count
            progressPct = wantCloudFetch ? 25 : 55
            if wantCloudFetch {
                runStage2bSelectiveCloudDownload(wantDelete: wantDelete)
            } else {
                runStage3VerifySSD(wantDelete: wantDelete)
            }
            return
        }

        setStep(id: "copy", state: .active)
        liveDetail = "Copying \(freshStatus.ready_to_transfer_count) new photos (\(String(format: "%.2f", freshStatus.ready_to_transfer_gb)) GB)..."

        let py = pythonPath
        let script = engineScript

        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: py)
            proc.arguments = [script, "transfer", "--json-stream"]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            defer {
                outPipe.fileHandleForReading.readabilityHandler = nil
                try? outPipe.fileHandleForReading.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForWriting.close()
            }

            var copied = 0
            var copiedBytes = 0
            var dups = 0
            var errs = 0
            var errMsg = ""
            var lineBuffer = ""

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                lineBuffer += chunk
                let parts = lineBuffer.components(separatedBy: "\n")
                lineBuffer = parts.last ?? ""
                for line in parts.dropLast() where !line.isEmpty {
                    guard let lData = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: lData) as? [String: Any]
                    else { continue }
                    let type = obj["type"] as? String ?? ""
                    let msg = obj["message"] as? String ?? ""
                    let pct = obj["pct"] as? Double
                    if type == "start" {
                        let tot = obj["total_candidates"] as? Int ?? 0
                        let totB = Int64(obj["total_bytes"] as? Int ?? 0)
                        DispatchQueue.main.async {
                            self.dlTotalItems = tot
                            self.dlBytesTotal = totB
                            self.dlCurrentIndex = 0
                            self.dlBytesDone = 0
                            self.logActivity(msg)
                        }
                    } else if type == "progress" {
                        let cur = obj["current"] as? Int ?? 0
                        let tot = obj["total"] as? Int ?? 0
                        let cBytes = Int64(obj["copied_bytes"] as? Int ?? 0)
                        DispatchQueue.main.async {
                            self.dlCurrentIndex = cur
                            self.dlTotalItems = tot
                            self.dlBytesDone = cBytes
                            self.onBadgeUpdate?(" \(cur)/\(tot)", true)
                            if cur % 200 == 0 || cur == tot {
                                self.logActivity(msg)
                            }
                        }
                    } else if type == "done" {
                        copied = obj["copied"] as? Int ?? copied
                        copiedBytes = obj["copied_bytes"] as? Int ?? copiedBytes
                        dups = obj["duplicates_skipped"] as? Int ?? dups
                        errs = obj["errors"] as? Int ?? errs
                    } else if type == "error" {
                        errMsg = msg
                        errs += 1
                    }
                    DispatchQueue.main.async {
                        if !msg.isEmpty { self.liveDetail = msg }
                        if let pct = pct {
                            // Map 0..100 transfer into 15..55 overall progress
                            self.progressPct = 15.0 + (pct * 0.40)
                        }
                    }
                }
            }

            do {
                try proc.run()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                proc.waitUntilExit()
            } catch {
                DispatchQueue.main.async {
                    self.failStep(id: "copy", reason: error.localizedDescription)
                    self.finishWithFailure("Transfer failed to start. Deletion was blocked for safety.")
                }
                return
            }

            outPipe.fileHandleForReading.readabilityHandler = nil
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            DispatchQueue.main.async {
                if proc.terminationStatus != 0 || errs > 0 {
                    let reason = !errMsg.isEmpty ? errMsg : (!errText.isEmpty ? errText : "\(errs) copy errors")
                    self.failStep(id: "copy", reason: reason)
                    if wantDelete {
                        self.setStep(id: "clear", state: .failed("Blocked for safety — transfer had errors"))
                    }
                    self.finishWithFailure("Copy encountered an error. Nothing was deleted from your Mac.")
                    return
                }

                self.summaryCopiedCount = copied
                self.summaryCopiedGB = Double(copiedBytes) / 1073741824.0
                self.summaryDuplicatesSkipped = dups
                self.setStep(
                    id: "copy",
                    state: .success("Copied \(copied) files (\(String(format: "%.2f", self.summaryCopiedGB)) GB) • \(dups) duplicates skipped")
                )
                self.progressPct = wantCloudFetch ? 30 : 55
                if wantCloudFetch {
                    self.runStage2bSelectiveCloudDownload(wantDelete: wantDelete)
                } else {
                    self.runStage3VerifySSD(wantDelete: wantDelete)
                }
            }
        }
    }

    private func runStage2bSelectiveCloudDownload(wantDelete: Bool) {
        setStep(id: "cloud", state: .active)
        liveDetail = "Building missing-only iCloud list (excluding all files already on External SSD)..."

        ensurePhotosAuth { granted in
            guard granted else {
                self.failStep(id: "cloud", reason: "Photos access not granted")
                self.finishWithFailure("Allow Photos access in System Settings → Privacy & Security → Photos.")
                return
            }

            let py = self.pythonPath
            let script = self.engineScript
            let backupRoot = self.status?.backup_root ?? "/Volumes/ExternalSSD/iCloud Photos Backup"

            DispatchQueue.global(qos: .userInitiated).async {
                let res = Self.runCommandSync(executable: py, arguments: [script, "list-missing-cloud"])
                guard res.exitCode == 0,
                      let data = res.stdout.data(using: .utf8),
                      let resp = try? JSONDecoder().decode(MissingCloudResponse.self, from: data),
                      resp.ok,
                      let items = resp.items
                else {
                    DispatchQueue.main.async {
                        self.failStep(id: "cloud", reason: "Could not read missing iCloud items.")
                        self.finishWithFailure("Stopped safely before clearing anything.")
                    }
                    return
                }

                let skippedOnSSD = resp.skipped_already_on_ssd ?? 0
                let totalExpectedBytes = Int64(resp.total_bytes ?? 0)
                if items.isEmpty {
                    DispatchQueue.main.async {
                        self.setStep(id: "cloud", state: .skipped("0 missing in iCloud (all \(skippedOnSSD) already on SSD)"))
                        self.logActivity("All items already backed up on External SSD (\(skippedOnSSD) skipped).")
                        self.progressPct = 65
                        self.runStage3VerifySSD(wantDelete: wantDelete)
                    }
                    return
                }

                DispatchQueue.main.async {
                    self.dlTotalItems = items.count
                    self.dlBytesTotal = totalExpectedBytes
                    self.dlCurrentIndex = 0
                    self.dlBytesDone = 0
                    self.logActivity("Starting missing-only iCloud download: \(items.count) items (\(String(format: "%.2f", Double(totalExpectedBytes)/1073741824.0)) GB) • skipped \(skippedOnSSD) already on SSD.")
                }

                var downloaded = 0
                var downloadedBytes: Int64 = 0
                var contentDups = 0
                var failed = 0
                var stoppedReason: String? = nil

                for (idx, item) in items.enumerated() {
                    var breakLoop = false
                    autoreleasepool {
                        // Check cancel / SSD mount / Mac free space >= 5 GB guard
                        var shouldStop = false
                        DispatchQueue.main.sync { shouldStop = self.cancelRequested }
                        if shouldStop {
                            stoppedReason = "Paused by user at \(idx)/\(items.count) — resume anytime with 0 duplicates."
                            breakLoop = true
                            return
                        }
                        if !FileManager.default.fileExists(atPath: backupRoot) {
                            stoppedReason = "External SSD disconnected at \(idx)/\(items.count)."
                            breakLoop = true
                            return
                        }
                        if let macFree = Self.macFreeSpaceBytes(), macFree < 5 * 1024 * 1024 * 1024 {
                            stoppedReason = "Paused safely: Mac disk fell below 5 GB free. Clear already-verified photos first, then resume!"
                            breakLoop = true
                            return
                        }

                        let estMB = Double(item.estimated_size) / 1048576.0
                        DispatchQueue.main.async {
                            let pct = 30.0 + (Double(idx) / Double(max(items.count, 1))) * 35.0
                            self.progressPct = pct
                            self.dlCurrentIndex = idx + 1
                            self.currentFileName = item.original_filename
                            self.currentFilePct = 0.0
                            self.liveDetail = "Downloading [\(idx + 1)/\(items.count)]: \(item.original_filename) (\(String(format: "%.1f", estMB)) MB)"
                            self.onBadgeUpdate?(" ↓\(idx + 1)/\(items.count)", true)
                        }

                        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.local_identifier], options: nil).firstObject else {
                            failed += 1
                            return
                        }

                        let resources = PHAssetResource.assetResources(for: asset)
                        let primary = resources.first(where: { $0.type == .photo || $0.type == .video })
                            ?? resources.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo })
                            ?? resources.first
                        guard let resource = primary else {
                            failed += 1
                            return
                        }

                        let partPath = (backupRoot as NSString).appendingPathComponent(".staging_\(item.uuid).part")
                        try? FileManager.default.removeItem(atPath: partPath)

                        let opts = PHAssetResourceRequestOptions()
                        opts.isNetworkAccessAllowed = true
                        opts.progressHandler = { progress in
                            DispatchQueue.main.async {
                                self.currentFilePct = max(0.0, min(100.0, progress * 100.0))
                            }
                        }

                        let sem = DispatchSemaphore(value: 0)
                        var writeErr: Error? = nil
                        PHAssetResourceManager.default().writeData(for: resource, toFile: URL(fileURLWithPath: partPath), options: opts) { err in
                            writeErr = err
                            sem.signal()
                        }
                        sem.wait()

                        if writeErr != nil {
                            try? FileManager.default.removeItem(atPath: partPath)
                            failed += 1
                            return
                        }

                        let ingestRes = Self.runCommandSync(
                            executable: py,
                            arguments: [
                                script, "ingest-staged",
                                "--uuid", item.uuid,
                                "--cloud-guid", item.cloud_guid,
                                "--part-path", partPath,
                                "--orig-filename", item.original_filename,
                                "--rel-dir", item.rel_dir,
                                "--fallback-ext", item.ext,
                                "--media-kind", "\(item.media_kind)",
                                "--date-created", "\(item.date_created_unix)"
                            ]
                        )
                        if ingestRes.exitCode == 0,
                           let iData = ingestRes.stdout.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: iData) as? [String: Any],
                           (obj["ok"] as? Bool) == true
                        {
                            let fsz = Int64(obj["file_size"] as? Int ?? 0)
                            if (obj["duplicate"] as? Bool) == true {
                                contentDups += 1
                            } else {
                                downloaded += 1
                                downloadedBytes += fsz
                            }
                            let snapDone = downloadedBytes
                            let snapDl = downloaded
                            DispatchQueue.main.async {
                                self.dlBytesDone = snapDone
                                self.currentFilePct = 100.0
                                if snapDl == 1 || snapDl % 10 == 0 || fsz > 15 * 1024 * 1024 {
                                    self.logActivity("Saved \(snapDl)/\(items.count) (\(String(format: "%.2f", Double(snapDone)/1073741824.0)) GB) — latest: \(item.original_filename)")
                                }
                            }
                        } else {
                            try? FileManager.default.removeItem(atPath: partPath)
                            failed += 1
                        }
                    }
                    if breakLoop { break }
                }

                // Clean any macOS ._ files created on ExFAT
                _ = Self.runCommandSync(executable: "/usr/sbin/dot_clean", arguments: ["-m", backupRoot])

                let dlGB = Double(downloadedBytes) / 1073741824.0
                DispatchQueue.main.async {
                    self.summaryCopiedCount += downloaded
                    self.summaryCopiedGB += dlGB
                    self.summaryDuplicatesSkipped += skippedOnSSD + contentDups
                    self.progressPct = 65

                    if let stop = stoppedReason {
                        self.setStep(
                            id: "cloud",
                            state: .skipped("Downloaded \(downloaded) (\(String(format: "%.2f", dlGB)) GB) • \(stop)")
                        )
                    } else if failed > 0 {
                        self.setStep(
                            id: "cloud",
                            state: .success("Downloaded \(downloaded) (\(String(format: "%.2f", dlGB)) GB), \(failed) skipped/unavailable • \(skippedOnSSD) already on SSD skipped")
                        )
                    } else {
                        self.setStep(
                            id: "cloud",
                            state: .success("Downloaded \(downloaded) missing (\(String(format: "%.2f", dlGB)) GB) • \(skippedOnSSD) already on SSD skipped")
                        )
                    }
                    self.runStage3VerifySSD(wantDelete: wantDelete)
                }
            }
        }
    }

    nonisolated private static func macFreeSpaceBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = vals.volumeAvailableCapacityForImportantUsage
        {
            return bytes
        }
        return nil
    }

    private func runStage3VerifySSD(wantDelete: Bool) {
        setStep(id: "verify", state: .active)
        logActivity("Safety check: verifying all backed-up files exist & match size on External SSD...")

        let py = pythonPath
        let script = engineScript

        DispatchQueue.global(qos: .userInitiated).async {
            let res = Self.runCommandSync(executable: py, arguments: [script, "list-clearable"])
            DispatchQueue.main.async {
                guard res.exitCode == 0,
                      let data = res.stdout.data(using: .utf8),
                      let resp = try? JSONDecoder().decode(ClearableResponse.self, from: data),
                      resp.ok,
                      let items = resp.items
                else {
                    let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let reason = detail.isEmpty ? "exit \(res.exitCode)" : detail
                    self.failStep(id: "verify", reason: "Could not verify files on External SSD (\(reason)).")
                    if wantDelete {
                        self.setStep(id: "clear", state: .failed("Blocked for safety — SSD verification failed"))
                    }
                    self.finishWithFailure("SSD safety verification failed (\(reason)). Nothing was deleted from your Mac.")
                    return
                }

                let failedQA = resp.failed_qa_skipped ?? 0
                let count = items.count
                let totalGB = resp.total_gb ?? 0

                if failedQA > 0 {
                    self.failStep(id: "verify", reason: "\(failedQA) files missing or mismatched on SSD!")
                    if wantDelete {
                        self.setStep(id: "clear", state: .failed("Blocked for safety — fix SSD archive first"))
                    }
                    self.finishWithFailure("Safety gate blocked deletion because \(failedQA) files did not match on External SSD.")
                    return
                }

                self.summaryVerifiedCount = count
                self.summaryVerifiedGB = totalGB
                self.setStep(
                    id: "verify",
                    state: .success("Verified \(count) files (\(String(format: "%.2f", totalGB)) GB) ready on External SSD")
                )
                self.logActivity("QA passed: \(count) files (\(String(format: "%.2f", totalGB)) GB) verified intact on External SSD.")
                self.progressPct = 78

                if !wantDelete {
                    self.finishSuccessfully(note: "All local photos are verified on External SSD. Your Mac copies were kept untouched.")
                    return
                }

                if count == 0 {
                    self.setStep(id: "clear", state: .skipped("No local Mac photos left to clear"))
                    self.finishSuccessfully(note: "Nothing left to clear on your Mac.")
                    return
                }

                self.runStage4ClearInternalSpace(items: items, totalGB: totalGB)
            }
        }
    }

    private func runStage4ClearInternalSpace(items: [ClearableItem], totalGB: Double) {
        setStep(id: "clear", state: .active)
        liveDetail = "All \(items.count) files verified on External SSD. Waiting for your confirmation..."

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Ready to Free \(String(format: "%.2f", totalGB)) GB on Your Mac"
        alert.informativeText = """
        ✅ External SSD Safety Check PASSED:
        All \(items.count) photos & videos are confirmed ready and intact in:
        /Volumes/ExternalSSD/iCloud Photos Backup

        Next step:
        Apple Photos will move ONLY these \(items.count) verified items into Photos → Recently Deleted (30-day undo safety net).

        After that, open Photos → Recently Deleted → Delete All to immediately free \(String(format: "%.2f", totalGB)) GB on your Mac and iPhone.
        """
        alert.addButton(withTitle: "Move \(items.count) Verified Items to Recently Deleted")
        alert.addButton(withTitle: "Cancel (Keep on Mac)")
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else {
            setStep(id: "clear", state: .skipped("Cancelled by user — kept on Mac"))
            finishSuccessfully(note: "Your SSD backup is verified and ready. You chose to keep the copies on your Mac for now.")
            return
        }

        let localIDs = items.map { $0.local_identifier }
        ensurePhotosAuth { granted in
            guard granted else {
                self.failStep(id: "clear", reason: "Photos permission not granted")
                self.finishWithFailure("Allow PhotoOffload in System Settings → Privacy & Security → Photos, then retry.")
                return
            }

            self.logActivity("Fetching \(localIDs.count) verified photos in Apple Photos...")
            DispatchQueue.global(qos: .userInitiated).async {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: localIDs, options: nil)
                let fetchedCount = fetched.count
                guard fetchedCount > 0 else {
                    DispatchQueue.main.async {
                        self.setStep(id: "clear", state: .skipped("No active matching items left in Photos"))
                        self.finishSuccessfully(note: "All verified items were already removed from Photos.")
                    }
                    return
                }

                DispatchQueue.main.async {
                    self.logActivity("Waiting for you to confirm Apple Photos' dialog (then Photos moves \(fetchedCount) items — may take 15–60s)...")
                    self.progressPct = 90
                }

                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.deleteAssets(fetched)
                }) { success, error in
                    Task { @MainActor in
                        if success {
                            self.markClearedInManifest(localIDs: localIDs)
                            self.summaryClearedCount = fetchedCount
                            self.summaryClearedGB = totalGB
                            self.summaryDidMoveToRecentlyDeleted = true
                            self.setStep(
                                id: "clear",
                                state: .success("Moved \(fetchedCount) verified items to Photos → Recently Deleted")
                            )
                            self.postNotification(
                                title: "PhotoOffload Complete",
                                body: "\(fetchedCount) verified items moved to Photos → Recently Deleted. Empty Recently Deleted to reclaim \(String(format: "%.1f", totalGB)) GB."
                            )
                            self.finishSuccessfully(
                                note: "Open Photos → Utilities → Recently Deleted → click Delete All to immediately free \(String(format: "%.2f", totalGB)) GB on your Mac & iPhone."
                            )
                        } else {
                            let reason = error?.localizedDescription ?? "Cancelled in Apple Photos dialog"
                            self.setStep(id: "clear", state: .skipped("Not deleted (\(reason))"))
                            self.finishSuccessfully(note: "Your SSD backup is verified and safe. Internal Mac photos were not deleted.")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Secondary Tools

    func runQuickQAAudit() {
        guard !isBusy else { return }
        guard status?.ssd_mounted == true else {
            lastError = "Connect External SSD to run a QA Audit."
            return
        }
        isBusy = true
        lastError = nil
        liveDetail = "Running full SSD archive integrity audit..."
        let py = pythonPath
        let script = engineScript
        DispatchQueue.global(qos: .userInitiated).async {
            let res = Self.runCommandSync(executable: py, arguments: [script, "verify"])
            DispatchQueue.main.async {
                self.isBusy = false
                let msg = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if res.exitCode == 0 {
                    self.liveDetail = msg
                    self.postNotification(title: "SSD QA Audit Passed", body: msg)
                } else {
                    self.lastError = msg.isEmpty ? res.stderr : msg
                }
            }
        }
    }

    func tagVerifiedAlbumInPhotos() {
        guard !isBusy else { return }
        guard status?.ssd_mounted == true else {
            lastError = "Connect External SSD first."
            return
        }
        isBusy = true
        lastError = nil
        liveDetail = "Finding SSD-verified items to tag in Apple Photos..."
        let py = pythonPath
        let script = engineScript

        DispatchQueue.global(qos: .userInitiated).async {
            let res = Self.runCommandSync(executable: py, arguments: [script, "list-clearable"])
            DispatchQueue.main.async {
                guard res.exitCode == 0,
                      let data = res.stdout.data(using: .utf8),
                      let resp = try? JSONDecoder().decode(ClearableResponse.self, from: data),
                      resp.ok,
                      let items = resp.items,
                      !items.isEmpty
                else {
                    self.isBusy = false
                    self.lastError = "No SSD-verified local photos found to tag."
                    return
                }
                let localIDs = items.map { $0.local_identifier }
                self.ensurePhotosAuth { granted in
                    guard granted else {
                        self.isBusy = false
                        self.lastError = "Allow Photos access in System Settings → Privacy & Security → Photos."
                        return
                    }
                    let albumName = "SSD Verified - Safe to Clear"
                    DispatchQueue.global(qos: .userInitiated).async {
                        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: localIDs, options: nil)
                        let opts = PHFetchOptions()
                        opts.predicate = NSPredicate(format: "title = %@", albumName)
                        let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: opts).firstObject
                        PHPhotoLibrary.shared().performChanges({
                            if let album = existing, let req = PHAssetCollectionChangeRequest(for: album) {
                                req.addAssets(fetched)
                            } else {
                                let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
                                createReq.addAssets(fetched)
                            }
                        }) { success, error in
                            Task { @MainActor in
                                self.isBusy = false
                                if success {
                                    self.liveDetail = "Tagged \(fetched.count) verified items in Photos album \"\(albumName)\"."
                                } else {
                                    self.lastError = error?.localizedDescription ?? "Failed to tag album."
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func setStep(id: String, state: StepState) {
        if let idx = journeySteps.firstIndex(where: { $0.id == id }) {
            journeySteps[idx].state = state
        }
    }

    private func failStep(id: String, reason: String) {
        setStep(id: id, state: .failed(reason))
    }

    private func finishSuccessfully(note: String) {
        isBusy = false
        stopElapsedTimer()
        progressPct = 100
        summaryNote = note
        logActivity("Completed successfully.")
        phase = .done
        runCheck(advanceToDecide: false)
    }

    private func finishWithFailure(_ message: String) {
        isBusy = false
        stopElapsedTimer()
        lastError = message
        summaryNote = message
        logActivity("Stopped: \(message)")
        phase = .done
        runCheck(advanceToDecide: false)
    }

    private func ensurePhotosAuth(_ completion: @escaping @MainActor (Bool) -> Void) {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current == .authorized {
            completion(true)
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { newStatus in
            Task { @MainActor in
                completion(newStatus == .authorized)
            }
        }
    }

    private func markClearedInManifest(localIDs: [String]) {
        let tmpFile = NSTemporaryDirectory() + "photo_offload_cleared_\(UUID().uuidString).txt"
        try? localIDs.joined(separator: "\n").write(toFile: tmpFile, atomically: true, encoding: .utf8)
        let py = pythonPath
        let script = engineScript
        DispatchQueue.global(qos: .utility).async {
            _ = Self.runCommandSync(executable: py, arguments: [script, "mark-cleared", "--uuids-file", tmpFile])
            try? FileManager.default.removeItem(atPath: tmpFile)
        }
    }

    func openBackupFolder() {
        let path = status?.backup_root ?? "/Volumes/ExternalSSD/iCloud Photos Backup"
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } else {
            lastError = "Backup folder not accessible (plug in External SSD)."
        }
    }

    func openPhotosApp() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Photos.app"))
    }

    private func postNotification(title: String, body: String) {
        let escapedTitle = title.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBody = body.replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(escapedBody)\" with title \"\(escapedTitle)\""
        DispatchQueue.global(qos: .utility).async {
            _ = Self.runCommandSync(executable: "/usr/bin/osascript", arguments: ["-e", script])
        }
    }

    nonisolated private static func runCommandSync(executable: String, arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        return autoreleasepool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            defer {
                try? outPipe.fileHandleForReading.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForWriting.close()
            }

            do {
                try proc.run()
            } catch {
                return (-1, "", error.localizedDescription)
            }

            // Close parent's write ends immediately so EOF arrives cleanly and FDs never leak!
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()

            // Drain stdout & stderr concurrently BEFORE waitUntilExit() to prevent 64 KB pipe buffer deadlock!
            let group = DispatchGroup()
            var outData = Data()
            var errData = Data()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            group.wait()
            proc.waitUntilExit()

            let outStr = String(data: outData, encoding: .utf8) ?? ""
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            return (proc.terminationStatus, outStr, errStr)
        }
    }
}

// MARK: - Guided Process Journey View

struct WidgetContentView: View {
    @ObservedObject var manager: OffloadManager
    var onOpenWindow: (() -> Void)?
    var isStandaloneWindow: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "photo.stack.fill")
                    .foregroundColor(.accentColor)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 1) {
                    Text("PhotoOffload Assistant")
                        .font(.headline)
                    Text("iPhone → Mac → External SSD")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isStandaloneWindow {
                    Button(action: { manager.toggleAlwaysOnTop() }) {
                        Image(systemName: manager.alwaysOnTop ? "pin.fill" : "pin")
                            .foregroundColor(manager.alwaysOnTop ? .accentColor : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(manager.alwaysOnTop ? "Unpin from top" : "Keep window on top")
                } else if let openWin = onOpenWindow {
                    Button(action: openWin) {
                        Image(systemName: "pin")
                    }
                    .buttonStyle(.borderless)
                    .help("Open as desktop window")
                }
            }

            // 4-Step Visual Journey Bar
            JourneyProgressBar(currentPhase: manager.phase)

            Divider()

            // Main Phase Content
            switch manager.phase {
            case .check:
                Step1CheckView(manager: manager)
            case .decide:
                Step2DecideView(manager: manager)
            case .running:
                Step3RunningView(manager: manager)
            case .done:
                Step4DoneView(manager: manager)
            }

            if let err = manager.lastError, manager.phase != .done {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08))
                    .cornerRadius(6)
            }

            Divider()

            // Footer Utility Bar
            HStack(spacing: 10) {
                Button("Open SSD Folder") { manager.openBackupFolder() }
                    .buttonStyle(.link)
                    .font(.caption)
                Button("Open Photos") { manager.openPhotosApp() }
                    .buttonStyle(.link)
                    .font(.caption)
                Spacer()
                Menu {
                    Toggle("Auto-copy when External SSD connects", isOn: $manager.autoTransferOnMount)
                    Divider()
                    Button("Tag Verified Photos in Album") { manager.tagVerifiedAlbumInPhotos() }
                        .disabled(manager.isBusy || manager.status?.ssd_mounted != true)
                    Button("Run SSD QA Audit") { manager.runQuickQAAudit() }
                        .disabled(manager.isBusy || manager.status?.ssd_mounted != true)
                    Divider()
                    Button("Quit PhotoOffload") { NSApp.terminate(nil) }
                } label: {
                    Text("More")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(16)
        .frame(width: 430)
    }
}

// MARK: - Journey Bar

struct JourneyProgressBar: View {
    let currentPhase: WizardPhase

    private let labels: [(WizardPhase, String)] = [
        (.check, "1. Check"),
        (.decide, "2. Decide"),
        (.running, "3. Run"),
        (.done, "4. Done")
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(labels.enumerated()), id: \.offset) { idx, item in
                let isDone = currentPhase.rawValue > item.0.rawValue || (currentPhase == .done && item.0 == .done)
                let isCurrent = currentPhase == item.0 && item.0 != .done
                HStack(spacing: 4) {
                    if isDone {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption2)
                    } else {
                        Circle()
                            .fill(isCurrent ? Color.accentColor : Color.secondary.opacity(0.3))
                            .frame(width: 7, height: 7)
                    }
                    Text(item.1)
                        .font(.caption2.weight(isCurrent ? .bold : .regular))
                        .foregroundColor(isCurrent ? .primary : (isDone ? .green : .secondary))
                }
                if idx < labels.count - 1 {
                    Rectangle()
                        .fill(isDone ? Color.green.opacity(0.5) : Color.secondary.opacity(0.2))
                        .frame(height: 1)
                }
            }
        }
    }
}

// MARK: - Step 1: Check Photos & Disks

struct Step1CheckView: View {
    @ObservedObject var manager: OffloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Step 1: Check Your Photos & Disks")
                .font(.subheadline.weight(.semibold))
            Text("Scan your Mac Photos library, iCloud download queue, and external External SSD. Nothing will be copied or deleted during this check.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let st = manager.status {
                DiskSummaryCard(status: st)
            }

            Button(action: { manager.runCheck(advanceToDecide: true) }) {
                HStack(spacing: 8) {
                    if manager.isChecking {
                        ProgressView().scaleEffect(0.65)
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                    Text(manager.isChecking ? "Analyzing Photos & Disks..." : "Check Photos & Disks")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(manager.isChecking || manager.isBusy)

            if !manager.liveDetail.isEmpty && !manager.isChecking {
                Text(manager.liveDetail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Step 2: Review Diagnosis & Decide

struct Step2DecideView: View {
    @ObservedObject var manager: OffloadManager

    var body: some View {
        if let st = manager.status {
            VStack(alignment: .leading, spacing: 11) {
                Text("Step 2: Review & Choose Action")
                    .font(.subheadline.weight(.semibold))

                DiskSummaryCard(status: st)

                // Plain-English Diagnosis Box
                VStack(alignment: .leading, spacing: 6) {
                    Text("What we found:")
                        .font(.caption.weight(.semibold))

                    DiagnosisRow(
                        icon: "externaldrive.fill",
                        color: .green,
                        text: "Already backed up & verified on SSD: \(st.archived_count) items (\(String(format: "%.1f", st.archived_gb)) GB)"
                    )
                    DiagnosisRow(
                        icon: "arrow.down.circle",
                        color: st.ready_to_transfer_count > 0 ? .blue : .secondary,
                        text: st.ready_to_transfer_count > 0
                            ? "New on Mac (not on SSD yet): \(st.ready_to_transfer_count) items (\(String(format: "%.1f", st.ready_to_transfer_gb)) GB)"
                            : "New on Mac (not on SSD yet): 0 — everything local is already on SSD"
                    )
                    DiagnosisRow(
                        icon: "icloud.and.arrow.down",
                        color: .purple,
                        text: "Waiting in iCloud to download: \(st.photos_cloud_only_count) items (\(String(format: "%.1f", st.photos_cloud_only_gb)) GB)"
                    )
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)

                if st.mac_free_gb < 20 && st.photos_cloud_only_count > 0 {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.caption)
                        Text("Your Mac only has \(String(format: "%.1f", st.mac_free_gb)) GB free. Freeing verified photos below will make space for the remaining \(st.photos_cloud_only_count) iCloud items to download.")
                            .font(.caption2)
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.12))
                    .cornerRadius(6)
                }

                // Decision Checkboxes
                VStack(alignment: .leading, spacing: 8) {
                    if st.photos_cloud_only_count > 0 {
                        Toggle(isOn: $manager.alsoDownloadMissingCloud) {
                            Text("Download \(st.photos_cloud_only_count) missing photos from iCloud → SSD")
                                .font(.caption.weight(.semibold))
                        }
                        Text("Downloads ONLY photos not yet on External SSD (skips all \(st.archived_count) already backed up). Pauses safely if Mac disk < 5 GB free.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                        Divider()
                    }

                    Toggle(isOn: $manager.alsoFreeInternalSpace) {
                        Text("Also free internal Mac space after SSD verification")
                            .font(.caption.weight(.semibold))
                    }
                    Text(
                        manager.alsoFreeInternalSpace
                            ? "Safety rule: Deletion ONLY runs after External SSD is verified ready with every file intact. Items move to Photos → Recently Deleted (30-day safety net), and iCloud won't re-download them once cleared."
                            : "Copy-only mode: Your photos will be backed up & verified on External SSD, and nothing will be removed from your Mac."
                    )
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.06))
                .cornerRadius(8)

                // Exact Preview of What Will Happen Next
                VStack(alignment: .leading, spacing: 4) {
                    Text("What will happen when you click Start:")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                    if st.ready_to_transfer_count > 0 {
                        Text("• Copy \(st.ready_to_transfer_count) new local items (\(String(format: "%.1f", st.ready_to_transfer_gb)) GB) to External SSD (0 duplicates)")
                            .font(.caption2)
                    } else {
                        Text("• Skip local copy (all \(st.photos_local_count) local items are already on External SSD)")
                            .font(.caption2)
                    }
                    if manager.alsoDownloadMissingCloud && st.photos_cloud_only_count > 0 {
                        Text("• Selectively download ONLY the \(st.photos_cloud_only_count) missing iCloud items → External SSD (skips all \(st.archived_count) on SSD)")
                            .font(.caption2)
                            .foregroundColor(.blue)
                    }
                    Text("• Re-verify every file exists & matches size on External SSD")
                        .font(.caption2)
                    if manager.alsoFreeInternalSpace {
                        let totalAfter = st.ready_to_clear_count + st.ready_to_transfer_count
                        let gbAfter = st.ready_to_clear_gb + st.ready_to_transfer_gb
                        Text("• Move \(totalAfter) SSD-verified items (\(String(format: "%.1f", gbAfter)) GB) to Photos → Recently Deleted")
                            .font(.caption2)
                            .foregroundColor(.orange)
                    } else {
                        Text("• Keep all photos on your Mac (no deletion)")
                            .font(.caption2)
                    }
                }
                .padding(.horizontal, 4)

                // Action Row
                let wantCloud = manager.alsoDownloadMissingCloud && st.photos_cloud_only_count > 0
                let nothingToDo = (!wantCloud && st.ready_to_transfer_count == 0 && (!manager.alsoFreeInternalSpace || st.ready_to_clear_count == 0))
                HStack(spacing: 8) {
                    Button("Re-check") {
                        manager.runCheck(advanceToDecide: true)
                    }
                    .buttonStyle(.bordered)
                    .disabled(manager.isChecking)

                    Button(action: { manager.startGuidedProcess() }) {
                        Text(startButtonTitle(st: st))
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(manager.alsoFreeInternalSpace && st.ready_to_transfer_count == 0 && !wantCloud ? .orange : .accentColor)
                    .controlSize(.large)
                    .disabled(!st.ssd_mounted || nothingToDo || manager.isBusy)
                }

                if !st.ssd_mounted {
                    Text("Plug in External SSD and click Re-check to enable Start.")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private func startButtonTitle(st: OffloadStatus) -> String {
        let wantCloud = manager.alsoDownloadMissingCloud && st.photos_cloud_only_count > 0
        if wantCloud && manager.alsoFreeInternalSpace {
            return "Start: Fetch Missing & Free Space"
        } else if wantCloud {
            return "Start: Fetch \(st.photos_cloud_only_count) Missing → SSD"
        } else if st.ready_to_transfer_count > 0 && manager.alsoFreeInternalSpace {
            return "Start: Copy \(st.ready_to_transfer_count) & Free Space"
        } else if st.ready_to_transfer_count > 0 {
            return "Start: Copy \(st.ready_to_transfer_count) to SSD"
        } else if manager.alsoFreeInternalSpace && st.ready_to_clear_count > 0 {
            return "Start: Verify SSD & Free \(String(format: "%.1f", st.ready_to_clear_gb)) GB"
        } else {
            return "Everything Already Backed Up"
        }
    }
}

// MARK: - Step 3: Live Execution Journey

struct Step3RunningView: View {
    @ObservedObject var manager: OffloadManager

    private var elapsedFormatted: String {
        let m = manager.elapsedSeconds / 60
        let s = manager.elapsedSeconds % 60
        return String(format: "%02d:%02d", m, s)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                    Text("Step 3: Working...")
                        .font(.subheadline.weight(.semibold))
                }
                Spacer()
                Text("Elapsed \(elapsedFormatted)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }

            ProgressView(value: manager.progressPct, total: 100)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(manager.journeySteps) { step in
                    JourneyStepRow(step: step)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            // Always-visible Live Status Card (current file + transfer counters)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Current Status")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.accentColor)
                    Spacer()
                    if manager.dlTotalItems > 0 {
                        let doneGB = Double(manager.dlBytesDone) / 1073741824.0
                        let totalGB = Double(manager.dlBytesTotal) / 1073741824.0
                        let pctItems = Double(manager.dlCurrentIndex) * 100.0 / Double(max(manager.dlTotalItems, 1))
                        Text("\(manager.dlCurrentIndex)/\(manager.dlTotalItems) (\(String(format: "%.1f", pctItems))%) • \(String(format: "%.2f", doneGB)) / \(String(format: "%.1f", totalGB)) GB")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.primary)
                    }
                }

                Text(manager.liveDetail)
                    .font(.caption)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if !manager.currentFileName.isEmpty && manager.dlTotalItems > 0 {
                    HStack(spacing: 6) {
                        ProgressView(value: manager.currentFilePct, total: 100)
                        Text("\(Int(manager.currentFilePct))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                            .frame(width: 32, alignment: .trailing)
                    }
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08))
            .cornerRadius(8)

            // Timestamped Activity Log
            if !manager.activityLog.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recent Activity:")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                    ForEach(Array(manager.activityLog.suffix(4).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.07))
                .cornerRadius(6)
            }

            if manager.journeySteps.contains(where: { $0.id == "cloud" && $0.state == .active }) {
                Button(manager.cancelRequested ? "Pausing after current file..." : "Pause Download Safely") {
                    manager.requestStop()
                }
                .buttonStyle(.bordered)
                .disabled(manager.cancelRequested)
            }
        }
    }
}

// MARK: - Step 4: Completion Summary

struct Step4DoneView: View {
    @ObservedObject var manager: OffloadManager

    var body: some View {
        let hadFailure = manager.lastError != nil
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: hadFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(hadFailure ? .red : .green)
                    .font(.title3)
                Text(hadFailure ? "Stopped Safely" : "Process Complete")
                    .font(.subheadline.weight(.semibold))
            }

            // Final checklist
            VStack(alignment: .leading, spacing: 6) {
                ForEach(manager.journeySteps) { step in
                    JourneyStepRow(step: step)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            if !manager.summaryNote.isEmpty {
                Text(manager.summaryNote)
                    .font(.caption)
                    .foregroundColor(hadFailure ? .red : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((hadFailure ? Color.red : Color.green).opacity(0.09))
                    .cornerRadius(6)
            }

            HStack(spacing: 8) {
                if manager.summaryDidMoveToRecentlyDeleted {
                    Button("Open Photos → Recently Deleted") {
                        manager.openPhotosApp()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                }
                Button("New Check") {
                    manager.resetToCheck()
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: manager.summaryDidMoveToRecentlyDeleted ? nil : .infinity)
            }
        }
    }
}

// MARK: - Reusable Subviews

struct DiskSummaryCard: View {
    let status: OffloadStatus

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Circle()
                    .fill(status.ssd_mounted ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text("External SSD")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(status.ssd_mounted ? "Connected • \(String(format: "%.1f", status.ssd_free_gb)) GB free" : "Not Connected")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(status.ssd_mounted ? .green : .orange)
            }
            HStack {
                Image(systemName: "laptopcomputer")
                    .foregroundColor(status.mac_free_gb < 20 ? .red : .secondary)
                    .font(.caption)
                Text("Mac Internal Disk")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Text("\(String(format: "%.1f", status.mac_free_gb)) GB free / \(String(format: "%.0f", status.mac_total_gb)) GB")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(status.mac_free_gb < 20 ? .red : .primary)
            }
            HStack {
                Image(systemName: status.power_source == "AC Power" ? "bolt.fill" : "battery.75")
                    .foregroundColor(status.power_source == "AC Power" ? .green : .orange)
                    .font(.caption)
                Text("Power: \(status.power_source)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                if let sync = status.last_icloud_sync {
                    Text("iCloud Sync: \(sync.suffix(8))")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            if let rdCount = status.recently_deleted_count, rdCount > 0 {
                Divider()
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "trash.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                    Text("\(rdCount) items (\(String(format: "%.1f", status.recently_deleted_gb ?? 0)) GB) waiting in Photos → Recently Deleted. Empty it to free Mac space now!")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
}

struct DiagnosisRow: View {
    let icon: String
    let color: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .foregroundColor(color)
                .font(.caption)
                .frame(width: 14)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct JourneyStepRow: View {
    let step: JourneyStep

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            switch step.state {
            case .pending:
                Image(systemName: "circle")
                    .foregroundColor(.secondary)
                    .font(.caption)
            case .active:
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 14, height: 14)
            case .success:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.caption)
            case .skipped:
                Image(systemName: "minus.circle.fill")
                    .foregroundColor(.secondary)
                    .font(.caption)
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
                    .font(.caption)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(.caption.weight(.medium))
                switch step.state {
                case .success(let detail):
                    Text(detail).font(.caption2).foregroundColor(.green).fixedSize(horizontal: false, vertical: true)
                case .skipped(let detail):
                    Text(detail).font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                case .failed(let detail):
                    Text(detail).font(.caption2).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                default:
                    EmptyView()
                }
            }
        }
    }
}

// MARK: - AppDelegate (Menu Bar + Desktop Window)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var desktopWindow: NSWindow?
    private let manager = OffloadManager.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: "PhotoOffload")
            btn.imagePosition = .imageLeading
            btn.action = #selector(togglePopover)
            btn.target = self
        }

        let popHosting = NSHostingController(
            rootView: WidgetContentView(
                manager: manager,
                onOpenWindow: { [weak self] in self?.openDesktopWidget() },
                isStandaloneWindow: false
            )
        )
        popHosting.sizingOptions = [.preferredContentSize]

        popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = popHosting

        manager.onBadgeUpdate = { [weak self] badge, ssdMounted in
            guard let btn = self?.statusItem.button else { return }
            let iconName = ssdMounted ? "externaldrive.badge.checkmark" : "photo.stack"
            btn.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "PhotoOffload")
            btn.title = badge
        }

        manager.onAlwaysOnTopChanged = { [weak self] pinned in
            guard let win = self?.desktopWindow else { return }
            win.level = pinned ? .floating : .normal
            win.collectionBehavior = pinned ? [.canJoinAllSpaces, .stationary] : []
        }

        openDesktopWidget()
    }

    @objc private func togglePopover() {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func openDesktopWidget() {
        popover.performClose(nil)
        if let win = desktopWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(
            rootView: WidgetContentView(manager: manager, onOpenWindow: nil, isStandaloneWindow: true)
        )
        hosting.sizingOptions = [.preferredContentSize]

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 340),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.contentViewController = hosting
        win.title = "PhotoOffload Assistant"
        win.isReleasedWhenClosed = false
        win.isMovableByWindowBackground = true
        win.level = manager.alwaysOnTop ? .floating : .normal
        if let screen = NSScreen.main {
            let rect = screen.visibleFrame
            win.setFrameTopLeftPoint(NSPoint(x: rect.maxX - 450, y: rect.maxY - 24))
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.desktopWindow = win
    }
}

// MARK: - Entry Point

// Raise soft open-file-descriptor limit for long-running multi-thousand-photo sessions
var rl = rlimit()
if getrlimit(RLIMIT_NOFILE, &rl) == 0 {
    rl.rlim_cur = min(rl.rlim_max, 8192)
    setrlimit(RLIMIT_NOFILE, &rl)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
