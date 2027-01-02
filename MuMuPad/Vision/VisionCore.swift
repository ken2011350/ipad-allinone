import SwiftUI
import Combine
import UIKit
import AVFoundation
import CoreImage
import VideoToolbox
import OnnxRuntimeBindings

// MARK: - 共用型別

/// 單一偵測結果。box 為正規化座標（0-1，左上原點），對應全畫面。
struct Detection: Identifiable, Equatable {
    var box: CGRect
    var label: String
    var confidence: Float
    var id: Int
}

// MARK: - 模型下載 / 快取

/// 模型首次使用時從官方來源下載到 App 容器並快取，驗證檔案大小，
/// 不把模型放進 repo。下載進度與狀態文字供畫面顯示。
final class ModelStore: ObservableObject {
    static let shared = ModelStore()

    @Published private(set) var progress: Double = 0
    @Published private(set) var statusText: String = ""

    private struct Spec {
        let url: URL
        let expectedSize: Int64
        let displayName: String
    }

    // 官方來源（已查證）：
    // - 車牌定位：ankandrew/open-image-models release "assets"（MIT）
    // - 車牌 OCR：ankandrew/cnn-ocr-lp release "arg-plates"（fast-plate-ocr，MIT）
    // - YOLOX：Megvii-BaseDetection/YOLOX release 0.1.1rc0（Apache-2.0）
    // - D-FINE-S：onnx-community/dfine_s_obj365-ONNX（Apache-2.0）
    private static let specs: [String: Spec] = [
        "plate-det.onnx": Spec(
            url: URL(string: "https://github.com/ankandrew/open-image-models/releases/download/assets/yolo-v9-t-384-license-plates-end2end.onnx")!,
            expectedSize: 7_771_218,
            displayName: "車牌定位模型"
        ),
        "plate-ocr.onnx": Spec(
            url: URL(string: "https://github.com/ankandrew/cnn-ocr-lp/releases/download/arg-plates/cct_xs_v2_global.onnx")!,
            expectedSize: 3_344_292,
            displayName: "車牌 OCR 模型"
        ),
        "yolox-nano.onnx": Spec(
            url: URL(string: "https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_nano.onnx")!,
            expectedSize: 3_659_407,
            displayName: "物體模型（速度）"
        ),
        "yolox-tiny.onnx": Spec(
            url: URL(string: "https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_tiny.onnx")!,
            expectedSize: 20_219_662,
            displayName: "物體模型（平衡）"
        ),
        "dfine-x-obj365-fp16.onnx": Spec(
            url: URL(string: "https://huggingface.co/onnx-community/dfine_x_obj365-ONNX/resolve/main/onnx/model_fp16.onnx")!,
            expectedSize: 126_313_084,
            displayName: "物體模型（極限 D-FINE-X）"
        ),
        "dfine-l-obj365-fp16.onnx": Spec(
            url: URL(string: "https://huggingface.co/onnx-community/dfine_l_obj365-ONNX/resolve/main/onnx/model_fp16.onnx")!,
            expectedSize: 63_358_184,
            displayName: "物體模型（品質 D-FINE-L）"
        ),
        "dfine-m-obj365-fp16.onnx": Spec(
            url: URL(string: "https://huggingface.co/onnx-community/dfine_m_obj365-ONNX/resolve/main/onnx/model_fp16.onnx")!,
            expectedSize: 39_941_755,
            displayName: "物體模型（D-FINE-M）"
        ),
        "dfine-s-obj365-fp16.onnx": Spec(
            url: URL(string: "https://huggingface.co/onnx-community/dfine_s_obj365-ONNX/resolve/main/onnx/model_fp16.onnx")!,
            expectedSize: 21_335_891,
            displayName: "物體模型（品質）"
        ),
    ]

    private let lock = NSLock()
    private var inflight: [String: Task<String, Error>] = [:]

    private init() {}

    private var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 確保模型已下載並驗證大小，回傳本機路徑。已快取且大小正確直接回傳。
    func ensureModel(_ filename: String) async throws -> String {
        guard let spec = Self.specs[filename] else {
            throw NSError(domain: "ModelStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "未知模型 \(filename)"])
        }
        let destination = modelsDirectory.appendingPathComponent(filename)
        if Self.fileSize(at: destination) == spec.expectedSize {
            return destination.path
        }

        lock.lock()
        if let existing = inflight[filename] {
            lock.unlock()
            return try await existing.value
        }
        let task = Task<String, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.download(spec: spec, filename: filename, destination: destination)
        }
        inflight[filename] = task
        lock.unlock()

        do {
            let path = try await task.value
            lock.lock()
            inflight[filename] = nil
            lock.unlock()
            return path
        } catch {
            lock.lock()
            inflight[filename] = nil
            lock.unlock()
            throw error
        }
    }

    private static func fileSize(at url: URL) -> Int64? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value
    }

    private func setStatus(_ text: String, progress: Double) {
        DispatchQueue.main.async { [weak self] in
            self?.statusText = text
            self?.progress = progress
        }
    }

    private func download(spec: Spec, filename: String, destination: URL) async throws -> String {
        // 大小不符的舊檔先刪，避免誤用損壞快取。
        try? FileManager.default.removeItem(at: destination)
        setStatus("下載\(spec.displayName)中…", progress: 0)

        let delegate = DownloadProgressDelegate { [weak self] fraction in
            self?.setStatus("下載\(spec.displayName)中…", progress: fraction)
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (tempURL, response) = try await session.download(from: spec.url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "ModelStore", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "\(spec.displayName)下載失敗（HTTP \(http.statusCode)）"])
        }
        let size = Self.fileSize(at: tempURL) ?? -1
        guard size == spec.expectedSize else {
            try? FileManager.default.removeItem(at: tempURL)
            throw NSError(domain: "ModelStore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "\(spec.displayName)大小驗證失敗（\(size) ≠ \(spec.expectedSize)），請重試"])
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        setStatus("\(spec.displayName)就緒", progress: 1)
        return destination.path
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Double) -> Void
    init(onProgress: @escaping (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // async download(from:) 會自行處理檔案，這裡不需動作。
    }
}

// MARK: - ONNX Runtime 封裝

/// 單一模型 session。CoreML EP 優先（GPU / Neural Engine），
/// 建立失敗自動退回 CPU。只在呼叫端的推論佇列存取。
final class ORTRunner {
    private let session: ORTSession
    let providerName: String

    private static let env: ORTEnv? = try? ORTEnv(loggingLevel: .warning)

    init(modelPath: String) throws {
        guard let env = Self.env else {
            throw NSError(domain: "ORTRunner", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "ONNX Runtime 初始化失敗"])
        }
        // 先試 CoreML EP。
        do {
            let options = try ORTSessionOptions()
            try options.setIntraOpNumThreads(4)
            let coreMLOptions = ORTCoreMLExecutionProviderOptions()
            try options.appendCoreMLExecutionProvider(with: coreMLOptions)
            session = try ORTSession(env: env, modelPath: modelPath, sessionOptions: options)
            providerName = "CoreML（GPU/ANE）"
            return
        } catch {
            // 退回 CPU。
            let options = try ORTSessionOptions()
            try options.setIntraOpNumThreads(4)
            session = try ORTSession(env: env, modelPath: modelPath, sessionOptions: options)
            providerName = "CPU"
        }
    }

    func runFloat(input: String, data: [Float], shape: [Int], outputs: [String]) throws -> [String: [Float]] {
        let tensorData = NSMutableData(bytes: data, length: data.count * MemoryLayout<Float>.size)
        let value = try ORTValue(tensorData: tensorData,
                                 elementType: .float,
                                 shape: shape.map { NSNumber(value: $0) })
        return try run(input: input, value: value, outputs: outputs)
    }

    func runUInt8(input: String, data: [UInt8], shape: [Int], outputs: [String]) throws -> [String: [Float]] {
        let tensorData = NSMutableData(bytes: data, length: data.count)
        let value = try ORTValue(tensorData: tensorData,
                                 elementType: .uInt8,
                                 shape: shape.map { NSNumber(value: $0) })
        return try run(input: input, value: value, outputs: outputs)
    }

    private func run(input: String, value: ORTValue, outputs: [String]) throws -> [String: [Float]] {
        let result = try session.run(withInputs: [input: value],
                                     outputNames: Set(outputs),
                                     runOptions: nil)
        var dict: [String: [Float]] = [:]
        for name in outputs {
            guard let output = result[name] else { continue }
            let data = try output.tensorData() as Data
            let count = data.count / MemoryLayout<Float>.size
            var floats = [Float](repeating: 0, count: count)
            _ = floats.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            dict[name] = floats
        }
        return dict
    }
}

// MARK: - 影像 helpers

/// stretch resize（不保持長寬比）。
func resizeCGImage(_ image: CGImage, _ width: Int, _ height: Int) -> CGImage? {
    guard width > 0, height > 0,
          let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return nil }
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
}

/// 依正規化座標（0-1，左上原點）裁切。
func cropCGImage(_ image: CGImage, normalizedRect: CGRect) -> CGImage? {
    let w = CGFloat(image.width)
    let h = CGFloat(image.height)
    let rect = CGRect(x: normalizedRect.minX * w, y: normalizedRect.minY * h,
                      width: normalizedRect.width * w, height: normalizedRect.height * h)
        .integral
        .intersection(CGRect(x: 0, y: 0, width: w, height: h))
    guard !rect.isNull, rect.width >= 2, rect.height >= 2 else { return nil }
    return image.cropping(to: rect)
}

/// 讀出 RGBA 像素（row-major）。
private func rgbaPixels(_ image: CGImage) -> [UInt8]? {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return ok ? pixels : nil
}

/// NCHW Float（RGB）。normalize=true 時除以 255。
func cgImageToNCHWFloat(_ image: CGImage, normalize: Bool) -> [Float] {
    guard let pixels = rgbaPixels(image) else { return [] }
    let width = image.width
    let height = image.height
    let plane = width * height
    var output = [Float](repeating: 0, count: plane * 3)
    let scale: Float = normalize ? 1.0 / 255.0 : 1.0
    for i in 0..<plane {
        output[i] = Float(pixels[i * 4]) * scale
        output[plane + i] = Float(pixels[i * 4 + 1]) * scale
        output[plane * 2 + i] = Float(pixels[i * 4 + 2]) * scale
    }
    return output
}

/// NCHW Float（BGR，YOLOX 官方前處理）。normalize=true 時除以 255。
func cgImageToNCHWFloatBGR(_ image: CGImage, normalize: Bool) -> [Float] {
    guard let pixels = rgbaPixels(image) else { return [] }
    let width = image.width
    let height = image.height
    let plane = width * height
    var output = [Float](repeating: 0, count: plane * 3)
    let scale: Float = normalize ? 1.0 / 255.0 : 1.0
    for i in 0..<plane {
        output[i] = Float(pixels[i * 4 + 2]) * scale
        output[plane + i] = Float(pixels[i * 4 + 1]) * scale
        output[plane * 2 + i] = Float(pixels[i * 4]) * scale
    }
    return output
}

/// NHWC UInt8（RGB）。
func cgImageToNHWCUInt8(_ image: CGImage) -> [UInt8] {
    guard let pixels = rgbaPixels(image) else { return [] }
    let count = image.width * image.height
    var output = [UInt8](repeating: 0, count: count * 3)
    for i in 0..<count {
        output[i * 3] = pixels[i * 4]
        output[i * 3 + 1] = pixels[i * 4 + 1]
        output[i * 3 + 2] = pixels[i * 4 + 2]
    }
    return output
}

/// letterbox：保持長寬比縮放、置中、灰色 114 填充。
/// 回傳影像與還原座標用的 scale / pad（像素）。
func letterboxCGImage(_ image: CGImage, _ size: Int) -> (image: CGImage, scale: CGFloat, padX: CGFloat, padY: CGFloat)? {
    let w = CGFloat(image.width)
    let h = CGFloat(image.height)
    guard w > 0, h > 0 else { return nil }
    let scale = min(CGFloat(size) / w, CGFloat(size) / h)
    let newW = (w * scale).rounded()
    let newH = (h * scale).rounded()
    let padX = (CGFloat(size) - newW) / 2
    let padY = (CGFloat(size) - newH) / 2
    guard let context = CGContext(
        data: nil, width: size, height: size,
        bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    let gray: CGFloat = 114.0 / 255.0
    context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    context.interpolationQuality = .medium
    // CGContext 原點在左下，padY 對稱所以上下一致。
    context.draw(image, in: CGRect(x: padX, y: padY, width: newW, height: newH))
    guard let result = context.makeImage() else { return nil }
    return (result, scale, padX, padY)
}

// MARK: - 相機

/// AVCaptureSession 管理：後鏡頭優先、直立方向幀、變焦 / 手電筒 / 翻鏡頭。
/// onFrame 的 CGImage 已是與預覽一致的直立方向。
final class CameraManager: NSObject {
    let session = AVCaptureSession()
    var onFrame: ((CGImage) -> Void)?

    private let sessionQueue = DispatchQueue(label: "mumupad.camera.session")
    private let frameQueue = DispatchQueue(label: "mumupad.camera.frames", qos: .userInitiated)
    private var videoOutput = AVCaptureVideoDataOutput()
    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var position: AVCaptureDevice.Position = .back
    private var configured = false
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var orientationObserver: NSObjectProtocol?

    func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.configured {
                self.configure()
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async { self.updateRotation() }
        }
        if orientationObserver == nil {
            orientationObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.updateRotation()
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func flip() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.position = self.position == .back ? .front : .back
            self.configure()
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async { self.updateRotation() }
        }
    }

    func setZoom(_ factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let device = self?.currentDevice else { return }
            let clamped = min(max(factor, 1), min(device.activeFormat.videoMaxZoomFactor, 8))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async { [weak self] in
            guard let device = self?.currentDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = on ? .on : .off
                device.unlockForConfiguration()
            } catch {}
        }
    }

    private func configure() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let currentInput {
            session.removeInput(currentInput)
            self.currentInput = nil
        }
        session.sessionPreset = .hd1280x720

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return
        }
        session.addInput(input)
        currentInput = input
        currentDevice = device

        if !configured {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: frameQueue)
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
            }
            configured = true
        }

        // 大範圍連續對焦（不鎖單一車牌）。
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {}

        DispatchQueue.main.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(
                device: device, previewLayer: nil
            )
            self.updateRotation()
        }
    }

    /// 依裝置方向更新擷取旋轉角，讓幀與預覽方向一致。
    private func updateRotation() {
        let angle: CGFloat
        if let coordinator = rotationCoordinator {
            angle = coordinator.videoRotationAngleForHorizonLevelCapture
        } else {
            angle = 90
        }
        sessionQueue.async { [weak self] in
            guard let self,
                  let connection = self.videoOutput.connection(with: .video),
                  connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
            if self.position == .front, connection.isVideoMirroringSupported {
                connection.isVideoMirrored = true
            }
        }
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var cgImage: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        if let cgImage {
            onFrame?(cgImage)
        }
    }
}

/// 相機預覽（aspectFill）。
struct CameraPreviewView: UIViewRepresentable {
    let manager: CameraManager

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = manager.session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        if uiView.previewLayer.session !== manager.session {
            uiView.previewLayer.session = manager.session
        }
        // 預覽旋轉角跟隨介面方向。
        if let connection = uiView.previewLayer.connection {
            let angle: CGFloat
            switch uiView.window?.windowScene?.interfaceOrientation {
            case .landscapeLeft: angle = 180
            case .landscapeRight: angle = 0
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}
