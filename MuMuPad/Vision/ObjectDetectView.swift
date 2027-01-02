import SwiftUI
import Combine
import UIKit

// MARK: - 物體辨識頁
//
// 三模式：
// - 速度：YOLOX-Nano（COCO 80 類，416）
// - 平衡：YOLOX-Tiny（COCO 80 類，416）
// - 品質：D-FINE-L Objects365 365 類 fp16（640），原生最頂規格；
//   推論持續太慢自動降規 D-FINE-M -> D-FINE-S -> YOLOX-Tiny 防卡頓。
// 預設品質優先。框以 IoU 配對固定 id + 平滑跟隨，繁中標籤 + 信心度。

private enum ObjectMode: String, CaseIterable, Identifiable {
    case speed = "速度"
    case balanced = "平衡"
    case quality = "品質"
    var id: String { rawValue }
}

private enum ObjectModelState: Equatable {
    case idle
    case loading
    case ready
    case failed(String)
}

private struct ObjectCandidate {
    var box: CGRect
    var label: String
    var confidence: Float
}

private struct ObjectTrack {
    var id: Int
    var box: CGRect
    var label: String
    var confidence: Float
    var lastSeen: Date
}

private func objectIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let intersection = a.intersection(b)
    guard !intersection.isNull, !intersection.isEmpty else { return 0 }
    let area = intersection.width * intersection.height
    let union = a.width * a.height + b.width * b.height - area
    guard union > 0 else { return 0 }
    return area / union
}

private func sigmoid(_ x: Float) -> Float {
    1 / (1 + exp(-x))
}

// MARK: - 引擎

final class ObjectEngine: ObservableObject {
    @Published private(set) var detections: [Detection] = []
    @Published private(set) var modelState: ObjectModelState = .idle
    @Published private(set) var providerName: String = ""
    @Published private(set) var inferenceMs: Double = 0
    @Published private(set) var fps: Double = 0
    @Published private(set) var inferenceError: String?
    @Published private(set) var frameSize: CGSize = .zero
    @Published private(set) var cameraHint: Bool = false
    @Published private(set) var isTorchOn: Bool = false
    @Published private(set) var activeModelName: String = ""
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
    @Published var mode: ObjectMode = .quality {
        didSet {
            if mode != oldValue {
                loadModelIfNeeded()
            }
        }
    }
    @Published var threshold: Double = 0.35 {
        didSet {
            stateLock.lock()
            thresholdValue = Float(threshold)
            stateLock.unlock()
        }
    }

    let camera = CameraManager()

    private let inferenceQueue = DispatchQueue(label: "mumupad.object.inference", qos: .userInitiated)
    private var runner: ORTRunner? // 只在 inferenceQueue 存取
    private var runnerModelFile: String = "" // 只在 inferenceQueue 存取

    private let stateLock = NSLock()
    private var busyFlag = false
    private var pausedFlag = false
    private var runningFlag = false
    private var readyFlag = false
    private var loadInProgressFlag = false
    private var hasFrameFlag = false
    private var lastFrameSize: CGSize = .zero
    private var thresholdValue: Float = 0.35
    private var currentMode: ObjectMode = .quality
    // 品質模式自動降規階梯（推論佇列存取）。
    private var qualityTier = 0 // 0=L, 1=M, 2=S, 3=YOLOX-Tiny
    private var slowStreak = 0

    private var tracks: [ObjectTrack] = []
    private var nextTrackID = 1
    private var lastMergeTime: CFAbsoluteTime = 0

    init() {
        camera.onFrame = { [weak self] image in
            self?.process(frame: image)
        }
    }

    var counts: [(label: String, count: Int)] {
        var dict: [String: Int] = [:]
        for detection in detections {
            dict[detection.label, default: 0] += 1
        }
        return dict.map { (label: $0.key, count: $0.value) }
            .sorted { $0.count > $1.count }
    }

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
        loadModelIfNeeded()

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

    func retryLoadModel() {
        loadModelIfNeeded()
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

    // MARK: 模型載入

    private func modelFile(for mode: ObjectMode, tier: Int) -> String {
        switch mode {
        case .speed: return "yolox-nano.onnx"
        case .balanced: return "yolox-tiny.onnx"
        case .quality:
            switch tier {
            case 0: return "dfine-l-obj365-fp16.onnx"
            case 1: return "dfine-m-obj365-fp16.onnx"
            case 2: return "dfine-s-obj365-fp16.onnx"
            default: return "yolox-tiny.onnx"
            }
        }
    }

    private func displayName(for file: String) -> String {
        switch file {
        case "yolox-nano.onnx": return "YOLOX-Nano"
        case "yolox-tiny.onnx": return "YOLOX-Tiny"
        case "dfine-l-obj365-fp16.onnx": return "D-FINE-L 365類"
        case "dfine-m-obj365-fp16.onnx": return "D-FINE-M 365類"
        case "dfine-s-obj365-fp16.onnx": return "D-FINE-S 365類"
        default: return file
        }
    }

    private func loadModelIfNeeded() {
        stateLock.lock()
        currentMode = mode
        guard !loadInProgressFlag else {
            stateLock.unlock()
            return
        }
        loadInProgressFlag = true
        readyFlag = false
        stateLock.unlock()

        let targetMode = mode
        DispatchQueue.main.async { [weak self] in
            self?.modelState = .loading
            self?.tracks = []
            self?.detections = []
        }

        inferenceQueue.async { [weak self] in
            guard let self else { return }
            let tier = targetMode == .quality ? self.qualityTier : 0
            let file = self.modelFile(for: targetMode, tier: tier)
            if self.runner != nil, self.runnerModelFile == file {
                self.stateLock.lock()
                self.readyFlag = true
                self.loadInProgressFlag = false
                self.stateLock.unlock()
                DispatchQueue.main.async { self.modelState = .ready }
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let path = try await ModelStore.shared.ensureModel(file)
                    self.inferenceQueue.async {
                        do {
                            let newRunner = try ORTRunner(modelPath: path)
                            self.runner = newRunner
                            self.runnerModelFile = file
                            self.stateLock.lock()
                            self.readyFlag = true
                            self.loadInProgressFlag = false
                            self.stateLock.unlock()
                            let provider = newRunner.providerName
                            let name = self.displayName(for: file)
                            DispatchQueue.main.async {
                                self.providerName = provider
                                self.activeModelName = name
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

    /// 品質模式推論持續 > 300ms 自動降一階（L->M->S->Tiny），防卡頓。
    private func noteInferenceTime(_ ms: Double, mode: ObjectMode) {
        guard mode == .quality, qualityTier < 3 else { return }
        if ms > 300 {
            slowStreak += 1
        } else {
            slowStreak = 0
        }
        guard slowStreak >= 5 else { return }
        slowStreak = 0
        qualityTier += 1
        DispatchQueue.main.async { [weak self] in
            self?.loadModelIfNeeded()
        }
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
        let modeSnapshot = currentMode
        let thresholdSnapshot = thresholdValue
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
            guard let runner = self.runner else { return }
            let file = self.runnerModelFile
            let startTime = CFAbsoluteTimeGetCurrent()
            do {
                let candidates: [ObjectCandidate]
                if file.hasPrefix("dfine") {
                    candidates = try self.runDFine(frame: frame, runner: runner, threshold: thresholdSnapshot)
                } else {
                    candidates = try self.runYOLOX(frame: frame, runner: runner, threshold: thresholdSnapshot)
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                self.noteInferenceTime(elapsedMs, mode: modeSnapshot)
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

    /// YOLOX：letterbox 416、BGR 0-255、grid/stride 解碼、sigmoid(obj)*sigmoid(cls)。
    private func runYOLOX(frame: CGImage, runner: ORTRunner, threshold: Float) throws -> [ObjectCandidate] {
        let size = 416
        guard let boxed = letterboxCGImage(frame, size) else { return [] }
        let input = cgImageToNCHWFloatBGR(boxed.image, normalize: false)
        guard input.count == 3 * size * size else { return [] }

        let outputs = try runner.runFloat(
            input: "images", data: input, shape: [1, 3, size, size], outputs: ["output"]
        )
        guard let raw = outputs["output"], raw.count >= 3549 * 85 else { return [] }

        // grid 座標（strides 8/16/32）。
        var grids: [(x: Float, y: Float, stride: Float)] = []
        for stride in [8, 16, 32] {
            let count = size / stride
            for gy in 0..<count {
                for gx in 0..<count {
                    grids.append((Float(gx), Float(gy), Float(stride)))
                }
            }
        }

        let frameW = CGFloat(frame.width)
        let frameH = CGFloat(frame.height)
        var candidates: [ObjectCandidate] = []

        for index in 0..<min(grids.count, raw.count / 85) {
            let base = index * 85
            let objectness = sigmoid(raw[base + 4])
            guard objectness > 0.05 else { continue }
            var bestClass = 0
            var bestScore: Float = 0
            for cls in 0..<80 {
                let score = objectness * sigmoid(raw[base + 5 + cls])
                if score > bestScore {
                    bestScore = score
                    bestClass = cls
                }
            }
            guard bestScore >= threshold else { continue }

            let grid = grids[index]
            let cx = (raw[base] + grid.x) * grid.stride
            let cy = (raw[base + 1] + grid.y) * grid.stride
            let w = exp(raw[base + 2]) * grid.stride
            let h = exp(raw[base + 3]) * grid.stride
            guard w.isFinite, h.isFinite, w > 2, h > 2 else { continue }

            // letterbox 座標還原回原圖正規化座標。
            let x1 = (CGFloat(cx - w / 2) - boxed.padX) / boxed.scale / frameW
            let y1 = (CGFloat(cy - h / 2) - boxed.padY) / boxed.scale / frameH
            let bw = CGFloat(w) / boxed.scale / frameW
            let bh = CGFloat(h) / boxed.scale / frameH
            let box = CGRect(x: x1, y: y1, width: bw, height: bh)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !box.isNull, box.width > 0.005, box.height > 0.005 else { continue }
            candidates.append(ObjectCandidate(
                box: box, label: cocoLabelsZH[bestClass], confidence: bestScore
            ))
        }
        return Self.nms(candidates)
    }

    /// D-FINE：stretch 640、RGB /255、logits sigmoid 取最大類（排除背景 0）、
    /// pred_boxes 為 cxcywh 正規化座標。
    private func runDFine(frame: CGImage, runner: ORTRunner, threshold: Float) throws -> [ObjectCandidate] {
        let size = 640
        guard let resized = resizeCGImage(frame, size, size) else { return [] }
        let input = cgImageToNCHWFloat(resized, normalize: true)
        guard input.count == 3 * size * size else { return [] }

        let outputs = try runner.runFloat(
            input: "pixel_values", data: input, shape: [1, 3, size, size],
            outputs: ["logits", "pred_boxes"]
        )
        guard let logits = outputs["logits"], let boxes = outputs["pred_boxes"],
              logits.count >= 300 * 366, boxes.count >= 300 * 4 else { return [] }

        var candidates: [ObjectCandidate] = []
        for index in 0..<300 {
            let base = index * 366
            var bestClass = 0
            var bestScore: Float = 0
            for cls in 1..<366 {
                let score = sigmoid(logits[base + cls])
                if score > bestScore {
                    bestScore = score
                    bestClass = cls
                }
            }
            guard bestScore >= threshold, bestClass < objects365LabelsZH.count else { continue }

            let cx = CGFloat(boxes[index * 4])
            let cy = CGFloat(boxes[index * 4 + 1])
            let w = CGFloat(boxes[index * 4 + 2])
            let h = CGFloat(boxes[index * 4 + 3])
            guard w > 0.005, h > 0.005 else { continue }
            let box = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !box.isNull, box.width > 0.005, box.height > 0.005 else { continue }
            candidates.append(ObjectCandidate(
                box: box, label: objects365LabelsZH[bestClass], confidence: bestScore
            ))
        }
        return Self.nms(candidates)
    }

    /// 同標籤 NMS，上限 30。
    private static func nms(_ candidates: [ObjectCandidate]) -> [ObjectCandidate] {
        let sorted = candidates.sorted { $0.confidence > $1.confidence }
        var kept: [ObjectCandidate] = []
        for candidate in sorted {
            if kept.contains(where: { $0.label == candidate.label && objectIoU($0.box, candidate.box) > 0.45 }) {
                continue
            }
            kept.append(candidate)
            if kept.count >= 30 { break }
        }
        return kept
    }

    // MARK: 追蹤合併（主執行緒）

    private func merge(candidates: [ObjectCandidate], inferenceMs elapsedMs: Double) {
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

        var pairs: [(iou: CGFloat, track: Int, candidate: Int)] = []
        for (trackIndex, track) in tracks.enumerated() {
            for (candidateIndex, candidate) in candidates.enumerated()
            where track.label == candidate.label {
                let iou = objectIoU(track.box, candidate.box)
                if iou >= 0.25 {
                    pairs.append((iou, trackIndex, candidateIndex))
                }
            }
        }
        pairs.sort { $0.iou > $1.iou }
        var usedTracks = Set<Int>()
        var assignment: [Int: Int] = [:]
        for pair in pairs where !usedTracks.contains(pair.track) && assignment[pair.candidate] == nil {
            usedTracks.insert(pair.track)
            assignment[pair.candidate] = pair.track
        }

        let mergeDate = Date()
        for (candidateIndex, candidate) in candidates.enumerated() {
            if let trackIndex = assignment[candidateIndex] {
                let old = tracks[trackIndex].box
                tracks[trackIndex].box = CGRect(
                    x: old.minX + (candidate.box.minX - old.minX) * 0.6,
                    y: old.minY + (candidate.box.minY - old.minY) * 0.6,
                    width: old.width + (candidate.box.width - old.width) * 0.6,
                    height: old.height + (candidate.box.height - old.height) * 0.6
                )
                tracks[trackIndex].confidence = candidate.confidence
                tracks[trackIndex].lastSeen = mergeDate
            } else {
                tracks.append(ObjectTrack(
                    id: nextTrackID, box: candidate.box, label: candidate.label,
                    confidence: candidate.confidence, lastSeen: mergeDate
                ))
                nextTrackID += 1
            }
        }
        tracks.removeAll { mergeDate.timeIntervalSince($0.lastSeen) > 0.8 }
        detections = tracks
            .sorted { $0.confidence > $1.confidence }
            .map { Detection(box: $0.box, label: $0.label, confidence: $0.confidence, id: $0.id) }
    }
}

// MARK: - 主畫面

struct ObjectDetectView: View {
    @StateObject private var engine = ObjectEngine()
    @ObservedObject private var modelStore = ModelStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showList = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreviewView(manager: engine.camera)
                    .frame(width: geo.size.width, height: geo.size.height)

                detectionOverlay(in: geo.size)
                    .allowsHitTesting(false)

                VStack(spacing: 10) {
                    topBar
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
                    countsLine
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
        .navigationTitle("物體辨識")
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
        .sheet(isPresented: $showList) {
            ObjectListSheet(engine: engine)
        }
    }

    private func mappedRect(_ box: CGRect, in size: CGSize) -> CGRect {
        let frame = engine.frameSize
        guard frame.width > 0, frame.height > 0, size.width > 0, size.height > 0 else {
            return CGRect(x: box.minX * size.width, y: box.minY * size.height,
                          width: box.width * size.width, height: box.height * size.height)
        }
        let frameAspect = frame.width / frame.height
        let viewAspect = size.width / size.height
        if frameAspect > viewAspect {
            let displayWidth = size.height * frameAspect
            let offsetX = (size.width - displayWidth) / 2
            return CGRect(x: offsetX + box.minX * displayWidth, y: box.minY * size.height,
                          width: box.width * displayWidth, height: box.height * size.height)
        } else {
            let displayHeight = size.width / frameAspect
            let offsetY = (size.height - displayHeight) / 2
            return CGRect(x: box.minX * size.width, y: offsetY + box.minY * displayHeight,
                          width: box.width * size.width, height: box.height * displayHeight)
        }
    }

    private func detectionOverlay(in size: CGSize) -> some View {
        ZStack {
            ForEach(engine.detections, id: \.id) { detection in
                let rect = mappedRect(detection.box, in: size)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.green, lineWidth: 3)
                    Text("\(detection.label) \(Int((detection.confidence * 100).rounded()))%")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.green, in: RoundedRectangle(cornerRadius: 6))
                        .offset(y: rect.minY < 110 ? 4 : -28)
                }
                .frame(width: max(rect.width, 28), height: max(rect.height, 20))
                .position(x: rect.midX, y: rect.midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var modelStatusText: String {
        switch engine.modelState {
        case .idle:
            return "模型未載入"
        case .loading:
            return modelStore.statusText.isEmpty ? "模型載入中…" : modelStore.statusText
        case .ready:
            let name = engine.activeModelName.isEmpty ? "模型就緒" : engine.activeModelName
            return engine.providerName.isEmpty ? name : "\(name) · \(engine.providerName)"
        case .failed:
            return "模型載入失敗"
        }
    }

    private var topBar: some View {
        VStack(spacing: 8) {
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
                Text("共 \(engine.detections.count) 個")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.55), in: Capsule())
            }

            Picker("模式", selection: $engine.mode) {
                ForEach(ObjectMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func hintPill(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.black.opacity(0.6), in: Capsule())
    }

    @ViewBuilder
    private var countsLine: some View {
        if !engine.counts.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(engine.counts, id: \.label) { item in
                        Text("\(item.label) ×\(item.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                }
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text("信心度門檻")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Slider(value: $engine.threshold, in: 0.1...0.9, step: 0.05)
                Text("\(Int((engine.threshold * 100).rounded()))%")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 44)
            }
            HStack(spacing: 10) {
                controlButton(
                    title: engine.isPaused ? "繼續" : "暫停",
                    systemImage: engine.isPaused ? "play.fill" : "pause.fill",
                    isActive: engine.isPaused
                ) { engine.togglePause() }
                controlButton(title: "翻鏡頭", systemImage: "camera.rotate", isActive: false) {
                    engine.flipCamera()
                }
                controlButton(
                    title: "手電筒",
                    systemImage: engine.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill",
                    isActive: engine.isTorchOn
                ) { engine.toggleTorch() }
                controlButton(title: "清單", systemImage: "list.bullet", isActive: false) {
                    showList = true
                }
            }
        }
        .padding(10)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 20))
    }

    private func controlButton(
        title: String, systemImage: String, isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.title3)
                Text(title)
                    .font(.caption2.weight(.semibold))
            }
            .frame(width: 70, height: 54)
            .foregroundStyle(isActive ? .yellow : .white)
            .background(.black.opacity(isActive ? 0.75 : 0.45), in: RoundedRectangle(cornerRadius: 14))
        }
        .accessibilityLabel(title)
    }

    private var modelOverlay: some View {
        VStack(spacing: 14) {
            switch engine.modelState {
            case .idle, .loading:
                ProgressView(value: min(max(modelStore.progress, 0), 1))
                    .frame(width: 220)
                Text(modelStore.statusText.isEmpty ? "下載 / 載入物體模型中…" : modelStore.statusText)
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
                Text("物體模型載入失敗")
                    .font(.headline)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                Button("重試") {
                    engine.retryLoadModel()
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

private struct ObjectListSheet: View {
    @ObservedObject var engine: ObjectEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if engine.detections.isEmpty {
                    ContentUnavailableView(
                        "目前沒有偵測到物體",
                        systemImage: "eye.slash",
                        description: Text("把鏡頭對準物體，或降低信心度門檻。")
                    )
                } else {
                    List {
                        Section("數量統計") {
                            ForEach(engine.counts, id: \.label) { item in
                                HStack {
                                    Text(item.label)
                                    Spacer()
                                    Text("×\(item.count)")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Section("偵測清單") {
                            ForEach(engine.detections, id: \.id) { detection in
                                HStack {
                                    Text("#\(detection.id) \(detection.label)")
                                    Spacer()
                                    Text("\(Int((detection.confidence * 100).rounded()))%")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("物體清單")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
