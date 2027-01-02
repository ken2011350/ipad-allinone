import SwiftUI
import Combine
import UIKit

// MARK: - 車牌辨識頁
//
// 管線（照既有網頁版邏輯）：
// 1. 每幀全畫面 stretch resize 384x384（YOLOv9-T 384 專用權重），plate-det.onnx 定位（NMS 已內建）。
// 2. 過濾 score / 框大小 / 長寬比，IoU 去重，上限 8 台。
// 3. 每框外擴後 crop resize 128x64，batch 送 plate-ocr.onnx。
// 4. 台灣格式 pattern 解碼（log 機率總分），平均字元信心 < 0.55 丟棄號碼。
// 5. 同號碼累計出現 2 次才確認進紀錄；框以 IoU 配對固定 id + 平滑跟隨。
// 6. 黑名單命中 -> 紅色橫幅 + 震動（無音效、無語音播報、無自動追焦）。
// 7. 確認號碼後查警政署失竊車（每號碼只查一次、快取，可關閉）。
//
// 共用基礎（ModelStore / ORTRunner / 影像 helpers / CameraManager /
// CameraPreviewView / Detection）由 VisionCore.swift 提供，本檔不重複定義。
// 假設 CameraManager.onFrame 的 CGImage 已是與預覽一致的直立方向，
// 框座標以正規化 0-1（左上原點）對應全畫面，再依 aspectFill 裁切映射到畫面。

// MARK: - 資料型別

/// 失竊查驗狀態。unchecked = 連不上 / 回應異常，誠實顯示「未查」，不假裝沒事。
enum StolenStatus: String {
    case checking
    case clear      // 查無資料（未查獲）
    case alert      // 有紀錄，提示打 110
    case unchecked  // 未查（連不上或回應異常）
}

/// 本機辨識紀錄（UserDefaults，保留 30 天）。
struct PlateRecord: Codable, Identifiable, Equatable {
    var id: UUID
    var plate: String
    var firstSeen: Date
    var lastSeen: Date
    var count: Int
    var stolenStatusRaw: String?

    var stolenStatus: StolenStatus? {
        guard let stolenStatusRaw else { return nil }
        return StolenStatus(rawValue: stolenStatusRaw)
    }
}

/// 紅色警示橫幅（黑名單 / 失竊）。
struct PlateBanner: Equatable {
    enum Kind: Equatable {
        case blacklist
        case stolen
    }
    var kind: Kind
    var plate: String
    var message: String
}

/// 追蹤中的車牌框（主執行緒專用）。
private struct PlateTrack {
    var id: Int
    var box: CGRect
    var plate: String?
    var confidence: Float
    var lastSeen: Date
}

/// 兩幀投票狀態（主執行緒專用）。
private struct PlateVoteState {
    var count: Int
    var lastSeen: Date
    var recorded: Bool
}

/// 單幀推論結果（推論佇列產生、主執行緒合併）。
private struct PlateCandidate {
    var box: CGRect
    var score: Float
    var plate: String?
    var ocrConfidence: Float
}

enum PlateModelState: Equatable {
    case idle
    case loading
    case ready
    case failed(String)
}

// MARK: - 解碼 / 幾何 helpers（檔案私有）

private let plateAlphabet: [Character] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_")
private let platePatterns = ["LLLDDDD", "LLDDDD", "LLLDDD", "DDDLLL", "LLDDD", "LLLDD"]
private let plateDigitIndices = Array(0...9)
// L 只能字母且排除 I（18）/ O（24）。
private let plateLetterIndices = Array(10...35).filter { $0 != 18 && $0 != 24 }
private let platePadIndex = 36

/// OCR 解碼：probs 為 10 slot x 37 類機率。
/// 每 pattern 算 log 機率總分（pattern 外 slot 用 pad "_" 機率），取最高分；
/// 全同字元跳過。回傳加連字號的號碼與平均字元信心。
private func decodePlate(probs: [Float]) -> (plate: String, confidence: Float)? {
    guard probs.count >= 10 * 37 else { return nil }

    var bestScore = -Double.infinity
    var bestChars: [Character] = []
    var bestConfidenceSum: Float = 0

    for pattern in platePatterns {
        let patternChars = Array(pattern)
        var total = 0.0
        var chars: [Character] = []
        var confidenceSum: Float = 0

        for slot in 0..<10 {
            let base = slot * 37
            if slot < patternChars.count {
                let allowed = patternChars[slot] == "L" ? plateLetterIndices : plateDigitIndices
                var bestIndex = allowed[0]
                var bestProb: Float = -Float.infinity
                for index in allowed where probs[base + index] > bestProb {
                    bestProb = probs[base + index]
                    bestIndex = index
                }
                let prob = min(max(bestProb, 0), 1)
                total += log(max(Double(prob), 1e-9))
                chars.append(plateAlphabet[bestIndex])
                confidenceSum += prob
            } else {
                let prob = min(max(probs[base + platePadIndex], 0), 1)
                total += log(max(Double(prob), 1e-9))
            }
        }

        if total > bestScore {
            bestScore = total
            bestChars = chars
            bestConfidenceSum = confidenceSum
        }
    }

    guard !bestChars.isEmpty, Set(bestChars).count > 1 else { return nil }

    // 字母段與數字段交界加連字號（ABC-1234 / 123-ABC）。
    var formatted = ""
    for (index, char) in bestChars.enumerated() {
        if index > 0, char.isLetter != bestChars[index - 1].isLetter {
            formatted.append("-")
        }
        formatted.append(char)
    }
    let averageConfidence = bestConfidenceSum / Float(bestChars.count)
    return (formatted, averageConfidence)
}

private func plateIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let intersection = a.intersection(b)
    guard !intersection.isNull, !intersection.isEmpty else { return 0 }
    let intersectionArea = intersection.width * intersection.height
    let unionArea = a.width * a.height + b.width * b.height - intersectionArea
    guard unionArea > 0 else { return 0 }
    return intersectionArea / unionArea
}

private func lerpRect(_ from: CGRect, _ to: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(
        x: from.minX + (to.minX - from.minX) * t,
        y: from.minY + (to.minY - from.minY) * t,
        width: from.width + (to.width - from.width) * t,
        height: from.height + (to.height - from.height) * t
    )
}

/// 比對用 key：去連字號 / 空白、轉大寫。
private func plateKey(_ plate: String) -> String {
    plate.uppercased().filter { $0.isLetter || $0.isNumber }
}


/// 同位置變體讀數判定：差一字，或少一碼且為子序列。
/// 連號車（兩邊都已確認）由呼叫端排除，不誤併。
private func isPlateVariant(_ a: String, _ b: String) -> Bool {
    let ka = Array(plateKey(a))
    let kb = Array(plateKey(b))
    if ka == kb { return false }
    if ka.count == kb.count {
        return zip(ka, kb).filter { $0 != $1 }.count == 1
    }
    let (short, long) = ka.count < kb.count ? (ka, kb) : (kb, ka)
    guard long.count - short.count == 1 else { return false }
    var i = 0
    for char in long where i < short.count {
        if char == short[i] { i += 1 }
    }
    return i == short.count
}

/// 使用者輸入正規化：驗證台灣格式（5-7 碼、字母段 + 數字段、不含 I/O），
/// 回傳加連字號的號碼；格式不正確回 nil。
private func formatPlateInput(_ raw: String) -> String? {
    let cleaned = Array(raw.uppercased().filter { $0.isLetter || $0.isNumber })
    guard (5...7).contains(cleaned.count),
          cleaned.contains(where: { $0.isLetter }),
          cleaned.contains(where: { $0.isNumber }),
          !cleaned.contains("I"),
          !cleaned.contains("O") else { return nil }

    var transitionIndex: Int?
    for index in 1..<cleaned.count where cleaned[index].isLetter != cleaned[index - 1].isLetter {
        guard transitionIndex == nil else { return nil } // 只能一段字母 + 一段數字
        transitionIndex = index
    }
    guard let transitionIndex else { return nil }
    return String(cleaned[..<transitionIndex]) + "-" + String(cleaned[transitionIndex...])
}

private func formatPlateDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_TW")
    formatter.dateFormat = "MM/dd HH:mm"
    return formatter.string(from: date)
}

// MARK: - 引擎

final class PlateEngine: ObservableObject {
    // 畫面狀態（只在主執行緒更新）
    @Published private(set) var detections: [Detection] = []
    @Published private(set) var records: [PlateRecord] = []
    @Published private(set) var blacklist: [String] = []
    @Published private(set) var modelState: PlateModelState = .idle
    @Published private(set) var providerName: String = ""
    @Published private(set) var inferenceMs: Double = 0
    @Published private(set) var fps: Double = 0
    @Published private(set) var inferenceError: String?
    @Published private(set) var frameSize: CGSize = .zero
    @Published private(set) var banner: PlateBanner?
    @Published private(set) var cameraHint: Bool = false
    @Published private(set) var lastConfirmedPlate: String?
    @Published private(set) var lastConfirmedStolenStatus: StolenStatus?
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var isTorchOn: Bool = false
    @Published var isPaused: Bool = false {
        didSet {
            stateLock.lock()
            pausedFlag = isPaused
            stateLock.unlock()
            if isPaused {
                tracks = []
                detections = []
            }
        }
    }
    @Published var stolenCheckEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(stolenCheckEnabled, forKey: Self.stolenToggleKey)
            if stolenCheckEnabled {
                // 開啟時補查目前畫面中已確認的號碼（不批量查舊紀錄）。
                DispatchQueue.main.async { [weak self] in
                    self?.checkTrackedPlatesForStolen()
                }
            }
        }
    }

    let camera = CameraManager()

    private static let recordsKey = "plateDetect.records.v1"
    private static let blacklistKey = "plateDetect.blacklist.v1"
    private static let stolenToggleKey = "plateDetect.stolenCheckEnabled"
    private static let recordRetentionDays: Double = 30
    private static let maxRecords = 2000

    private let inferenceQueue = DispatchQueue(label: "mumupad.plate.inference", qos: .userInitiated)
    private var detRunner: ORTRunner? // 只在 inferenceQueue 存取
    private var ocrRunner: ORTRunner? // 只在 inferenceQueue 存取

    private let stateLock = NSLock()
    private var busyFlag = false
    private var pausedFlag = false
    private var runningFlag = false
    private var readyFlag = false
    private var loadInProgressFlag = false
    private var hasFrameFlag = false
    private var lastFrameSize: CGSize = .zero

    // 主執行緒專用狀態
    private var tracks: [PlateTrack] = []
    private var nextTrackID = 1
    private var votes: [String: PlateVoteState] = [:]
    private var stolenCache: [String: StolenStatus] = [:]
    private var stolenInflight: Set<String> = []
    private var stolenAttemptAt: [String: Date] = [:]
    private var lastMergeTime: CFAbsoluteTime = 0
    private var bannerWorkItem: DispatchWorkItem?

    init() {
        records = Self.loadRecords()
        // 已查過的號碼（未查獲 / 警報）種回快取，重開 App 也不重查。
        for record in records {
            if let status = record.stolenStatus, status == .clear || status == .alert {
                stolenCache[record.plate] = status
            }
        }
        blacklist = UserDefaults.standard.stringArray(forKey: Self.blacklistKey) ?? []
        stolenCheckEnabled = UserDefaults.standard.object(forKey: Self.stolenToggleKey) as? Bool ?? true
        camera.onFrame = { [weak self] image in
            self?.process(frame: image)
        }
    }

    // MARK: 生命週期

    func start() {
        stateLock.lock()
        guard !runningFlag else {
            stateLock.unlock()
            return
        }
        runningFlag = true
        let needsHintCheck = !hasFrameFlag
        stateLock.unlock()

        camera.start()
        loadModelsIfNeeded()

        if needsHintCheck {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let hasFrame = self.hasFrameFlag
                let running = self.runningFlag
                self.stateLock.unlock()
                if running && !hasFrame {
                    self.cameraHint = true
                }
            }
        }
    }

    func stop() {
        stateLock.lock()
        runningFlag = false
        stateLock.unlock()

        if isTorchOn {
            isTorchOn = false
            camera.setTorch(false)
        }
        camera.stop()
        tracks = []
        detections = []
        cameraHint = false
    }

    func retryLoadModels() {
        loadModelsIfNeeded()
    }

    private func loadModelsIfNeeded() {
        stateLock.lock()
        guard !loadInProgressFlag, !readyFlag else {
            stateLock.unlock()
            return
        }
        loadInProgressFlag = true
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.modelState = .loading
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let detPath = try await ModelStore.shared.ensureModel("plate-det.onnx")
                let ocrPath = try await ModelStore.shared.ensureModel("plate-ocr.onnx")
                self.inferenceQueue.async {
                    do {
                        let det = try ORTRunner(modelPath: detPath)
                        let ocr = try ORTRunner(modelPath: ocrPath)
                        self.detRunner = det
                        self.ocrRunner = ocr
                        self.stateLock.lock()
                        self.readyFlag = true
                        self.loadInProgressFlag = false
                        self.stateLock.unlock()
                        let provider = det.providerName
                        DispatchQueue.main.async {
                            self.providerName = provider
                            self.modelState = .ready
                        }
                    } catch {
                        self.finishLoadFailure(error)
                    }
                }
            } catch {
                self.finishLoadFailure(error)
            }
        }
    }

    private func finishLoadFailure(_ error: Error) {
        stateLock.lock()
        loadInProgressFlag = false
        stateLock.unlock()
        let message = error.localizedDescription
        DispatchQueue.main.async { [weak self] in
            self?.modelState = .failed(message)
        }
    }

    // MARK: 相機控制

    func setZoom(_ factor: CGFloat) {
        let clamped = min(max(factor, 1), 8)
        zoom = clamped
        camera.setZoom(clamped)
    }

    func cycleZoom() {
        let next: CGFloat = zoom < 1.5 ? 2 : (zoom < 3 ? 4 : (zoom < 6 ? 8 : 1))
        setZoom(next)
    }

    func toggleTorch() {
        isTorchOn.toggle()
        camera.setTorch(isTorchOn)
    }

    func flipCamera() {
        camera.flip()
        tracks = []
        detections = []
    }

    func togglePause() {
        isPaused.toggle()
    }

    func dismissBanner() {
        bannerWorkItem?.cancel()
        bannerWorkItem = nil
        banner = nil
    }

    // MARK: 每幀推論

    private func process(frame: CGImage) {
        let size = CGSize(width: frame.width, height: frame.height)

        stateLock.lock()
        guard runningFlag, !pausedFlag, !busyFlag, readyFlag else {
            stateLock.unlock()
            return
        }
        busyFlag = true
        let sizeChanged = lastFrameSize != size
        let firstFrame = !hasFrameFlag
        lastFrameSize = size
        hasFrameFlag = true
        stateLock.unlock()

        if sizeChanged || firstFrame {
            DispatchQueue.main.async { [weak self] in
                self?.frameSize = size
                self?.cameraHint = false
            }
        }

        inferenceQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.busyFlag = false
                self.stateLock.unlock()
            }
            guard let det = self.detRunner, let ocr = self.ocrRunner else { return }

            let startTime = CFAbsoluteTimeGetCurrent()
            do {
                let candidates = try self.runPipeline(frame: frame, det: det, ocr: ocr)
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                DispatchQueue.main.async {
                    self.merge(candidates: candidates, inferenceMs: elapsedMs)
                    if self.inferenceError != nil {
                        self.inferenceError = nil
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.inferenceError = message
                }
            }
        }
    }

    /// 定位 + OCR。只在 inferenceQueue 執行。
    private func runPipeline(frame: CGImage, det: ORTRunner, ocr: ORTRunner) throws -> [PlateCandidate] {
        // 全畫面 stretch resize 384（非 letterbox），框座標 /384 即正規化座標。
        guard let resized = resizeCGImage(frame, 384, 384) else { return [] }
        let input = cgImageToNCHWFloat(resized, normalize: true)
        guard input.count == 3 * 384 * 384 else { return [] }

        let outputs = try det.runFloat(
            input: "images",
            data: input,
            shape: [1, 3, 384, 384],
            outputs: ["output0"]
        )
        guard let raw = outputs["output0"], raw.count >= 7 else { return [] }

        let originalWidth = CGFloat(frame.width)
        let originalHeight = CGFloat(frame.height)
        var boxes: [PlateCandidate] = []

        // output0 每列 [_, x1, y1, x2, y2, class, score]，座標為 384 像素空間。
        for rowStart in stride(from: 0, to: raw.count - 6, by: 7) {
            let score = raw[rowStart + 6]
            guard score.isFinite, score >= 0.28 else { continue }
            let x1 = min(max(CGFloat(raw[rowStart + 1]), 0), 384)
            let y1 = min(max(CGFloat(raw[rowStart + 2]), 0), 384)
            let x2 = min(max(CGFloat(raw[rowStart + 3]), 0), 384)
            let y2 = min(max(CGFloat(raw[rowStart + 4]), 0), 384)
            guard x2 > x1, y2 > y1 else { continue }

            let box = CGRect(
                x: x1 / 384,
                y: y1 / 384,
                width: (x2 - x1) / 384,
                height: (y2 - y1) / 384
            )
            let pixelWidth = box.width * originalWidth
            let pixelHeight = box.height * originalHeight
            guard pixelWidth >= 24, pixelHeight >= 10 else { continue }
            let aspect = pixelWidth / pixelHeight
            guard aspect >= 1.6, aspect <= 5.0 else { continue }

            boxes.append(PlateCandidate(box: box, score: score, plate: nil, ocrConfidence: 0))
        }

        // IoU > 0.45 去重（保留高分），上限 8 台。
        boxes.sort { $0.score > $1.score }
        var kept: [PlateCandidate] = []
        for candidate in boxes {
            if kept.contains(where: { plateIoU($0.box, candidate.box) > 0.45 }) { continue }
            kept.append(candidate)
            if kept.count >= 8 { break }
        }
        boxes = kept
        guard !boxes.isEmpty else { return boxes }

        // 每框外擴 x 3%、y 8% 後 crop，resize 128x64，batch 送 OCR。
        var batch: [UInt8] = []
        batch.reserveCapacity(boxes.count * 64 * 128 * 3)
        var batchBoxIndices: [Int] = []

        for (index, candidate) in boxes.enumerated() {
            let expanded = candidate.box
                .insetBy(dx: -candidate.box.width * 0.03, dy: -candidate.box.height * 0.08)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !expanded.isNull, !expanded.isEmpty,
                  let cropped = cropCGImage(frame, normalizedRect: expanded),
                  let ocrImage = resizeCGImage(cropped, 128, 64) else { continue }
            let pixels = cgImageToNHWCUInt8(ocrImage)
            guard pixels.count == 64 * 128 * 3 else { continue }
            batch.append(contentsOf: pixels)
            batchBoxIndices.append(index)
        }
        guard !batchBoxIndices.isEmpty else { return boxes }

        let batchCount = batchBoxIndices.count
        let ocrOutputs = try ocr.runUInt8(
            input: "input",
            data: batch,
            shape: [batchCount, 64, 128, 3],
            outputs: ["plate", "region"] // region 忽略
        )
        guard let plateRaw = ocrOutputs["plate"],
              plateRaw.count >= batchCount * 10 * 37 else { return boxes }

        for (batchIndex, boxIndex) in batchBoxIndices.enumerated() {
            let start = batchIndex * 10 * 37
            let probs = Array(plateRaw[start..<(start + 10 * 37)])
            if let decoded = decodePlate(probs: probs), decoded.confidence >= 0.55 {
                boxes[boxIndex].plate = decoded.plate
                boxes[boxIndex].ocrConfidence = decoded.confidence
            }
        }
        return boxes
    }

    // MARK: 追蹤 / 投票 / 確認（主執行緒）

    private func merge(candidates: [PlateCandidate], inferenceMs elapsedMs: Double) {
        inferenceMs = inferenceMs == 0 ? elapsedMs : inferenceMs * 0.7 + elapsedMs * 0.3

        let now = CFAbsoluteTimeGetCurrent()
        if lastMergeTime > 0 {
            let interval = now - lastMergeTime
            if interval > 0 {
                let instantFps = min(1 / interval, 60)
                fps = fps == 0 ? instantFps : fps * 0.7 + instantFps * 0.3
            }
        }
        lastMergeTime = now

        // IoU 貪婪配對，固定 id。
        var pairs: [(iou: CGFloat, track: Int, candidate: Int)] = []
        for (trackIndex, track) in tracks.enumerated() {
            for (candidateIndex, candidate) in candidates.enumerated() {
                let iou = plateIoU(track.box, candidate.box)
                if iou >= 0.25 {
                    pairs.append((iou, trackIndex, candidateIndex))
                }
            }
        }
        pairs.sort { $0.iou > $1.iou }

        var usedTracks = Set<Int>()
        var assignment: [Int: Int] = [:] // candidateIndex -> trackIndex
        for pair in pairs where !usedTracks.contains(pair.track) && assignment[pair.candidate] == nil {
            usedTracks.insert(pair.track)
            assignment[pair.candidate] = pair.track
        }

        let mergeDate = Date()
        for (candidateIndex, candidate) in candidates.enumerated() {
            if let trackIndex = assignment[candidateIndex] {
                tracks[trackIndex].box = lerpRect(tracks[trackIndex].box, candidate.box, 0.6)
                tracks[trackIndex].confidence = candidate.score
                if let plate = candidate.plate {
                    if let existing = tracks[trackIndex].plate,
                       existing != plate,
                       votes[existing]?.recorded == true,
                       votes[plate]?.recorded != true,
                       isPlateVariant(existing, plate) {
                        // 同位置變體讀數併回已確認車牌，不另建紀錄。
                    } else {
                        tracks[trackIndex].plate = plate
                    }
                }
                tracks[trackIndex].lastSeen = mergeDate
            } else {
                tracks.append(PlateTrack(
                    id: nextTrackID,
                    box: candidate.box,
                    plate: candidate.plate,
                    confidence: candidate.score,
                    lastSeen: mergeDate
                ))
                nextTrackID += 1
            }
        }
        // 短暫保留未配對框避免閃爍，超過 0.8 秒移除。
        tracks.removeAll { mergeDate.timeIntervalSince($0.lastSeen) > 0.8 }

        detections = tracks
            .sorted { $0.confidence > $1.confidence }
            .map { Detection(box: $0.box, label: $0.plate ?? "", confidence: $0.confidence, id: $0.id) }

        // 投票：同一幀同號碼只算一次。
        var seenPlates = Set<String>()
        for candidate in candidates {
            guard let plate = candidate.plate, seenPlates.insert(plate).inserted else { continue }
            // 變體讀數（差一字/少一碼）併回同位置已確認車牌；
            // 若該號碼本身也已確認（連號車），不併。
            if votes[plate]?.recorded != true,
               let confirmed = tracks.first(where: {
                   $0.plate != nil && $0.plate != plate
                       && votes[$0.plate!]?.recorded == true
                       && plateIoU($0.box, candidate.box) >= 0.25
                       && isPlateVariant($0.plate!, plate)
               })?.plate {
                registerVote(plate: confirmed)
            } else {
                registerVote(plate: plate)
            }
        }
        votes = votes.filter { mergeDate.timeIntervalSince($0.value.lastSeen) <= 60 }
    }

    private func registerVote(plate: String) {
        let now = Date()
        var state = votes[plate] ?? PlateVoteState(count: 0, lastSeen: now, recorded: false)
        if now.timeIntervalSince(state.lastSeen) > 12 {
            // 離開畫面一段時間後重新出現，重新投票、重新記錄一次。
            state.count = 0
            state.recorded = false
        }
        state.count += 1
        state.lastSeen = now
        votes[plate] = state

        guard state.count >= 2, !state.recorded else { return }
        state.recorded = true
        votes[plate] = state
        confirmPlate(plate)
    }

    private func confirmPlate(_ plate: String) {
        addOrUpdateRecord(plate)
        // 短牌（5 碼）不自動查失竊、不跳警報，避免誤讀觸發。
        guard plateKey(plate).count >= 6 else {
            lastConfirmedPlate = plate
            lastConfirmedStolenStatus = nil
            return
        }
        lastConfirmedPlate = plate
        lastConfirmedStolenStatus = records.first(where: { $0.plate == plate })?.stolenStatus

        if isBlacklisted(plate) {
            showBanner(
                kind: .blacklist,
                plate: plate,
                message: "黑名單車牌 \(plate)",
                autoDismiss: true
            )
            vibrate(.warning)
        }

        if stolenCheckEnabled {
            checkStolen(plate: plate)
        }
    }

    // MARK: 紀錄（本機，30 天）

    private func addOrUpdateRecord(_ plate: String) {
        let now = Date()
        if let index = records.firstIndex(where: { $0.plate == plate }) {
            records[index].count += 1
            records[index].lastSeen = now
            let record = records.remove(at: index)
            records.insert(record, at: 0)
        } else {
            records.insert(
                PlateRecord(
                    id: UUID(),
                    plate: plate,
                    firstSeen: now,
                    lastSeen: now,
                    count: 1,
                    stolenStatusRaw: stolenCache[plate]?.rawValue
                ),
                at: 0
            )
        }
        pruneRecords()
        persistRecords()
    }

    private func pruneRecords() {
        let cutoff = Date().addingTimeInterval(-Self.recordRetentionDays * 24 * 3600)
        records.removeAll { $0.lastSeen < cutoff }
        if records.count > Self.maxRecords {
            records = Array(records.prefix(Self.maxRecords))
        }
    }

    func deleteRecord(plate: String) {
        records.removeAll { $0.plate == plate }
        votes.removeValue(forKey: plate)
        persistRecords()
    }

    func clearRecords() {
        records = []
        votes = [:]
        lastConfirmedPlate = nil
        lastConfirmedStolenStatus = nil
        persistRecords()
    }

    private func persistRecords() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.recordsKey)
        }
    }

    private static func loadRecords() -> [PlateRecord] {
        guard let data = UserDefaults.standard.data(forKey: recordsKey),
              let decoded = try? JSONDecoder().decode([PlateRecord].self, from: data) else {
            return []
        }
        let cutoff = Date().addingTimeInterval(-recordRetentionDays * 24 * 3600)
        let pruned = decoded
            .filter { $0.lastSeen >= cutoff }
            .sorted { $0.lastSeen > $1.lastSeen }
        let capped = Array(pruned.prefix(maxRecords))
        if capped.count != decoded.count,
           let encoded = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(encoded, forKey: recordsKey)
        }
        return capped
    }

    // MARK: 黑名單（本機）

    func isBlacklisted(_ plate: String) -> Bool {
        guard !plate.isEmpty else { return false }
        let key = plateKey(plate)
        return blacklist.contains { plateKey($0) == key }
    }

    /// 框是否要顯示紅色（黑名單或已知失竊）。
    func isAlertPlate(_ plate: String) -> Bool {
        guard !plate.isEmpty else { return false }
        return isBlacklisted(plate) || stolenCache[plate] == .alert
    }

    /// 新增黑名單；成功回 nil，失敗回錯誤訊息。
    func addBlacklist(_ raw: String) -> String? {
        guard let formatted = formatPlateInput(raw) else {
            return "格式不正確，請輸入如 ABC-1234（台灣車牌不含 I、O）"
        }
        guard !isBlacklisted(formatted) else {
            return "已在黑名單中"
        }
        blacklist.append(formatted)
        blacklist.sort()
        persistBlacklist()

        if detections.contains(where: { plateKey($0.label) == plateKey(formatted) }) {
            showBanner(
                kind: .blacklist,
                plate: formatted,
                message: "黑名單車牌 \(formatted)",
                autoDismiss: true
            )
            vibrate(.warning)
        }
        return nil
    }

    func removeBlacklist(plates: [String]) {
        let keys = Set(plates.map(plateKey))
        blacklist.removeAll { keys.contains(plateKey($0)) }
        persistBlacklist()
        if let banner, banner.kind == .blacklist, keys.contains(plateKey(banner.plate)) {
            dismissBanner()
        }
    }

    private func persistBlacklist() {
        UserDefaults.standard.set(blacklist, forKey: Self.blacklistKey)
    }

    // MARK: 失竊查驗

    private func checkTrackedPlatesForStolen() {
        let plates = Set(tracks.compactMap { $0.plate })
        for plate in plates where votes[plate]?.recorded == true {
            checkStolen(plate: plate)
        }
    }

    /// 每號碼只查一次：clear / alert 走快取不再查；
    /// unchecked（連不上）至少間隔 60 秒才重試。
    private func checkStolen(plate: String) {
        if let cached = stolenCache[plate] {
            applyStolenStatus(plate: plate, status: cached)
            guard cached == .unchecked else { return }
            if let lastAttempt = stolenAttemptAt[plate],
               Date().timeIntervalSince(lastAttempt) < 60 {
                return
            }
        }
        guard !stolenInflight.contains(plate) else { return }

        stolenInflight.insert(plate)
        stolenAttemptAt[plate] = Date()
        updateRecordStolenStatus(plate: plate, status: .checking)
        if lastConfirmedPlate == plate {
            lastConfirmedStolenStatus = .checking
        }

        Task { [weak self] in
            let status = await Self.queryStolen(plate: plate)
            await MainActor.run {
                guard let self else { return }
                self.stolenInflight.remove(plate)
                self.stolenCache[plate] = status
                self.applyStolenStatus(plate: plate, status: status)
            }
        }
    }

    private func applyStolenStatus(plate: String, status: StolenStatus) {
        updateRecordStolenStatus(plate: plate, status: status)
        if lastConfirmedPlate == plate {
            lastConfirmedStolenStatus = status
        }
        if status == .alert {
            showBanner(
                kind: .stolen,
                plate: plate,
                message: "失竊車警報 \(plate)，請打 110",
                autoDismiss: false
            )
            vibrate(.error)
        }
    }

    private func updateRecordStolenStatus(plate: String, status: StolenStatus) {
        guard let index = records.firstIndex(where: { $0.plate == plate }) else { return }
        records[index].stolenStatusRaw = status.rawValue
        persistRecords()
    }

    /// 警政署失竊車查詢。回 CSV 含「查無資料」= 未查獲；
    /// 有其他內容 = 有紀錄；連不上 / 非 200 / 空回應 = 未查（不假裝沒事）。
    private static func queryStolen(plate: String) async -> StolenStatus {
        let encoded = plate.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? plate
        guard let url = URL(string: "https://eze8.npa.gov.tw/E82OpendataWebE/veh/query_veh?vehType=A&vehNumber=\(encoded)") else {
            return .unchecked
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return .unchecked
            }
            let big5 = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(UInt32(CFStringEncodings.big5.rawValue)))
            )
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: big5),
                  !text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty else {
                return .unchecked
            }
            return text.contains("查無資料") ? .clear : .alert
        } catch {
            return .unchecked
        }
    }

    // MARK: 橫幅 / 震動（無音效）

    private func showBanner(kind: PlateBanner.Kind, plate: String, message: String, autoDismiss: Bool) {
        banner = PlateBanner(kind: kind, plate: plate, message: message)
        bannerWorkItem?.cancel()
        bannerWorkItem = nil
        if autoDismiss {
            let item = DispatchWorkItem { [weak self] in
                self?.banner = nil
            }
            bannerWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: item)
        }
    }

    private func vibrate(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }
}

// MARK: - 主畫面

struct PlateDetectView: View {
    @StateObject private var engine = PlateEngine()
    @ObservedObject private var modelStore = ModelStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var showRecords = false
    @State private var showBlacklist = false
    @State private var pinchBaseZoom: CGFloat?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreviewView(manager: engine.camera)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .gesture(pinchGesture)

                detectionOverlay(in: geo.size)
                    .allowsHitTesting(false)

                VStack(spacing: 10) {
                    topBar
                    if let banner = engine.banner {
                        bannerView(banner)
                    }
                    if engine.cameraHint {
                        hintPill("若畫面全黑，請到「設定」允許 MuMuPad 使用相機")
                    }
                    if engine.isPaused {
                        hintPill("已暫停辨識")
                    }
                    Spacer()
                    if let error = engine.inferenceError {
                        hintPill("推論失敗：\(error)")
                    }
                    lastConfirmedLine
                    bottomBar
                }
                .padding(.horizontal, 12)
                .padding(.top, geo.safeAreaInsets.top + 8)
                .padding(.bottom, geo.safeAreaInsets.bottom + 10)

                if engine.modelState != .ready {
                    modelOverlay
                }
            }
        }
        .ignoresSafeArea()
        .navigationTitle("車牌辨識")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                engine.start()
            case .background, .inactive:
                engine.stop()
            @unknown default:
                break
            }
        }
        .sheet(isPresented: $showRecords) {
            PlateRecordsSheet(engine: engine)
        }
        .sheet(isPresented: $showBlacklist) {
            PlateBlacklistSheet(engine: engine)
        }
    }

    // MARK: 手勢

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                if pinchBaseZoom == nil {
                    pinchBaseZoom = engine.zoom
                }
                engine.setZoom((pinchBaseZoom ?? 1) * value)
            }
            .onEnded { _ in
                pinchBaseZoom = nil
            }
    }

    // MARK: 框線 overlay

    /// 正規化框座標 -> 畫面座標（依 aspectFill 裁切換算）。
    private func mappedRect(_ box: CGRect, in size: CGSize) -> CGRect {
        let frame = engine.frameSize
        guard frame.width > 0, frame.height > 0, size.width > 0, size.height > 0 else {
            return CGRect(
                x: box.minX * size.width,
                y: box.minY * size.height,
                width: box.width * size.width,
                height: box.height * size.height
            )
        }
        let frameAspect = frame.width / frame.height
        let viewAspect = size.width / size.height
        if frameAspect > viewAspect {
            let displayWidth = size.height * frameAspect
            let offsetX = (size.width - displayWidth) / 2
            return CGRect(
                x: offsetX + box.minX * displayWidth,
                y: box.minY * size.height,
                width: box.width * displayWidth,
                height: box.height * size.height
            )
        } else {
            let displayHeight = size.width / frameAspect
            let offsetY = (size.height - displayHeight) / 2
            return CGRect(
                x: box.minX * size.width,
                y: offsetY + box.minY * displayHeight,
                width: box.width * size.width,
                height: box.height * displayHeight
            )
        }
    }

    private func detectionOverlay(in size: CGSize) -> some View {
        ZStack {
            ForEach(engine.detections, id: \.id) { detection in
                let rect = mappedRect(detection.box, in: size)
                let isAlert = engine.isAlertPlate(detection.label)
                let color: Color = isAlert ? .red : .yellow
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(color, lineWidth: 3)
                    if !detection.label.isEmpty {
                        Text(detection.label)
                            .font(.system(.headline, design: .monospaced).weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(color, in: RoundedRectangle(cornerRadius: 6))
                            .offset(y: rect.minY < 110 ? 4 : -32)
                    }
                }
                .frame(width: max(rect.width, 28), height: max(rect.height, 20))
                .position(x: rect.midX, y: rect.midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: 頂部狀態列

    private var modelStatusText: String {
        switch engine.modelState {
        case .idle:
            return "模型未載入"
        case .loading:
            return modelStore.statusText.isEmpty ? "模型載入中…" : modelStore.statusText
        case .ready:
            return engine.providerName.isEmpty ? "模型就緒" : engine.providerName
        case .failed:
            return "模型載入失敗"
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.modelState == .ready ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(modelStatusText)
                    .lineLimit(1)
                Text(engine.fps > 0
                     ? "\(Int(engine.inferenceMs.rounded())) ms · \(Int(engine.fps.rounded())) FPS"
                     : "推論 -- ms")
                    .foregroundStyle(.white.opacity(0.75))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.black.opacity(0.55), in: Capsule())

            Spacer()

            Button {
                engine.stolenCheckEnabled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: engine.stolenCheckEnabled ? "shield.fill" : "shield.slash.fill")
                    Text("失竊查驗")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(engine.stolenCheckEnabled ? .green : .white.opacity(0.6))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.black.opacity(0.55), in: Capsule())
            }
            .accessibilityLabel(engine.stolenCheckEnabled ? "關閉失竊查驗" : "開啟失竊查驗")

            Button {
                engine.cycleZoom()
            } label: {
                Text(String(format: "%.1f×", Double(engine.zoom)))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.55), in: Capsule())
            }
            .accessibilityLabel("縮放倍率，點按切換")
        }
    }

    // MARK: 警示橫幅 / 提示

    private func bannerView(_ banner: PlateBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
            Text(banner.message)
                .font(.headline)
                .lineLimit(2)
            Spacer()
            if banner.kind == .stolen, let url = URL(string: "tel://110") {
                Link("打 110", destination: url)
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.white, in: Capsule())
                    .foregroundStyle(.red)
            }
            Button {
                engine.dismissBanner()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
            }
            .accessibilityLabel("關閉警示")
        }
        .foregroundStyle(.white)
        .padding(12)
        .background(.red.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
    }

    private func hintPill(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.black.opacity(0.6), in: Capsule())
    }

    /// 最近確認號碼 + 失竊狀態小字（未查獲綠色、未查橘色、警報紅色）。
    @ViewBuilder
    private var lastConfirmedLine: some View {
        if let plate = engine.lastConfirmedPlate {
            let status = engine.lastConfirmedStolenStatus
            let (text, color): (String, Color) = {
                switch status {
                case .clear:
                    return ("\(plate) · 未查獲失竊", .green)
                case .alert:
                    return ("\(plate) · 失竊警報，請打 110", .red)
                case .checking:
                    return ("\(plate) · 失竊查驗中…", .white.opacity(0.8))
                case .unchecked:
                    return ("\(plate) · 失竊未查（連不上）", .orange)
                case nil:
                    return engine.stolenCheckEnabled
                        ? ("\(plate) · 失竊未查", .white.opacity(0.8))
                        : ("\(plate) · 失竊查驗已關閉", .white.opacity(0.6))
                }
            }()
            Text(text)
                .font(.caption.weight(.bold))
                .foregroundStyle(color)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.black.opacity(0.6), in: Capsule())
        }
    }

    // MARK: 底部控制列

    private var bottomBar: some View {
        HStack(spacing: 10) {
            controlButton(
                title: engine.isPaused ? "繼續" : "暫停",
                systemImage: engine.isPaused ? "play.fill" : "pause.fill",
                isActive: engine.isPaused
            ) {
                engine.togglePause()
            }
            controlButton(title: "翻鏡頭", systemImage: "camera.rotate", isActive: false) {
                engine.flipCamera()
            }
            controlButton(
                title: "手電筒",
                systemImage: engine.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill",
                isActive: engine.isTorchOn
            ) {
                engine.toggleTorch()
            }
            controlButton(title: "紀錄", systemImage: "list.bullet.rectangle", isActive: false) {
                showRecords = true
            }
            .overlay(alignment: .topTrailing) {
                if !engine.records.isEmpty {
                    Text("\(engine.records.count)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.red, in: Capsule())
                        .offset(x: 6, y: -6)
                }
            }
            controlButton(title: "黑名單", systemImage: "hand.raised.fill", isActive: false) {
                showBlacklist = true
            }
        }
        .padding(10)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 20))
    }

    private func controlButton(
        title: String,
        systemImage: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.title3)
                Text(title)
                    .font(.caption2.weight(.semibold))
            }
            .frame(width: 62, height: 54)
            .foregroundStyle(isActive ? .yellow : .white)
            .background(.black.opacity(isActive ? 0.75 : 0.45), in: RoundedRectangle(cornerRadius: 14))
        }
        .accessibilityLabel(title)
    }

    // MARK: 模型載入 overlay

    private var modelOverlay: some View {
        VStack(spacing: 14) {
            switch engine.modelState {
            case .idle, .loading:
                ProgressView(value: min(max(modelStore.progress, 0), 1))
                    .frame(width: 220)
                Text(modelStore.statusText.isEmpty ? "下載 / 載入車牌模型中…" : modelStore.statusText)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                if modelStore.progress > 0 {
                    Text("\(Int((min(max(modelStore.progress, 0), 1) * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("車牌模型載入失敗")
                    .font(.headline)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                Button("重試") {
                    engine.retryLoadModels()
                }
                .buttonStyle(.borderedProminent)
            case .ready:
                EmptyView()
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 32)
    }
}

// MARK: - 紀錄清單

private struct PlateRecordsSheet: View {
    @ObservedObject var engine: PlateEngine
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var showClearConfirm = false
    @State private var copiedPlate: String?

    private var filteredRecords: [PlateRecord] {
        let query = plateKey(searchText)
        guard !query.isEmpty else { return engine.records }
        return engine.records.filter { plateKey($0.plate).contains(query) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Toggle("失竊查驗（警政署）", isOn: $engine.stolenCheckEnabled)
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                Divider()

                if filteredRecords.isEmpty {
                    ContentUnavailableView(
                        searchText.isEmpty ? "尚無辨識紀錄" : "找不到符合的車牌",
                        systemImage: "list.bullet.rectangle",
                        description: Text(searchText.isEmpty
                                          ? "同號碼辨識確認 2 次後會記錄在這裡，保留 30 天。"
                                          : "換個關鍵字試試。")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(filteredRecords) { record in
                            recordRow(record)
                        }
                        .onDelete { offsets in
                            offsets.map { filteredRecords[$0].plate }.forEach { engine.deleteRecord(plate: $0) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("辨識紀錄")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜尋車牌")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            copyAllRecords()
                        } label: {
                            Label("複製全部紀錄", systemImage: "doc.on.doc")
                        }
                        .disabled(engine.records.isEmpty)
                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Label("清除全部紀錄", systemImage: "trash")
                        }
                        .disabled(engine.records.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .confirmationDialog(
                "清除全部辨識紀錄？",
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button("清除全部", role: .destructive) {
                    engine.clearRecords()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("黑名單不會被清除。")
            }
            .overlay(alignment: .bottom) {
                if copiedPlate == "__all__" {
                    Text("已複製全部紀錄")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 16)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func recordRow(_ record: PlateRecord) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(record.plate)
                    .font(.system(.headline, design: .monospaced).weight(.bold))
                    .foregroundStyle(engine.isAlertPlate(record.plate) ? .red : .primary)
                Text("\(formatPlateDate(record.lastSeen)) · 出現 \(record.count) 次")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                stolenStatusText(record)
            }
            Spacer()
            Button {
                copyPlate(record.plate)
            } label: {
                Image(systemName: copiedPlate == record.plate ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copiedPlate == record.plate ? .green : .secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("複製車牌 \(record.plate)")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func stolenStatusText(_ record: PlateRecord) -> some View {
        switch record.stolenStatus {
        case .clear:
            Text("未查獲失竊")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        case .alert:
            Text("失竊警報 · 請打 110")
                .font(.caption.weight(.bold))
                .foregroundStyle(.red)
        case .checking:
            Text("失竊查驗中…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .unchecked:
            Text("失竊未查（連不上）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
        case nil:
            Text(engine.stolenCheckEnabled ? "失竊未查" : "失竊查驗已關閉")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func copyPlate(_ plate: String) {
        UIPasteboard.general.string = plate
        copiedPlate = plate
        resetCopiedFlag()
    }

    private func copyAllRecords() {
        let text = engine.records
            .map { "\($0.plate)\t\(formatPlateDate($0.lastSeen))\t\($0.count) 次" }
            .joined(separator: "\n")
        UIPasteboard.general.string = text
        copiedPlate = "__all__"
        resetCopiedFlag()
    }

    private func resetCopiedFlag() {
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedPlate = nil
        }
    }
}

// MARK: - 黑名單清單

private struct PlateBlacklistSheet: View {
    @ObservedObject var engine: PlateEngine
    @Environment(\.dismiss) private var dismiss

    @State private var input = ""
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    TextField("輸入車牌，如 ABC-1234", text: $input)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled(true)
                        .submitLabel(.done)
                        .onSubmit(addPlate)
                        .padding(10)
                        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    Button("新增", action: addPlate)
                        .buttonStyle(.borderedProminent)
                        .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding()

                if let errorText {
                    Text(errorText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }

                Text("辨識確認到黑名單車牌時，畫面顯示紅色警示並震動（無音效）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 10)

                Divider()

                if engine.blacklist.isEmpty {
                    ContentUnavailableView(
                        "黑名單是空的",
                        systemImage: "hand.raised",
                        description: Text("在上方輸入車牌新增。")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(engine.blacklist, id: \.self) { plate in
                            HStack {
                                Text(plate)
                                    .font(.system(.headline, design: .monospaced).weight(.bold))
                                    .foregroundStyle(.red)
                                Spacer()
                                Button(role: .destructive) {
                                    engine.removeBlacklist(plates: [plate])
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("刪除黑名單車牌 \(plate)")
                            }
                        }
                        .onDelete { offsets in
                            engine.removeBlacklist(plates: offsets.map { engine.blacklist[$0] })
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("黑名單")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func addPlate() {
        if let error = engine.addBlacklist(input) {
            errorText = error
        } else {
            input = ""
            errorText = nil
        }
    }
}
