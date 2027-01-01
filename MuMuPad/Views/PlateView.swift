import SwiftUI
import AVFoundation

/// 車牌辨識入口：相機預覽 + 辨識介面架構。
/// 誠實標示：模型尚未串接（YOLOv9 定位 + CCT 字元辨識需轉 CoreML 後接上），
/// 目前只顯示即時預覽與框線，不會讀出車牌號碼。
struct PlateView: View {
    var body: some View {
        ZStack {
            CameraPreview().ignoresSafeArea()
            RoundedRectangle(cornerRadius: 12)
                .stroke(.yellow, lineWidth: 3)
                .padding(40)
            VStack {
                Spacer()
                Text("車牌辨識模型尚未串接，目前僅相機預覽")
                    .padding(10)
                    .background(.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.bottom, 24)
            }
        }
        .navigationTitle("車牌辨識")
    }
}

struct CameraPreview: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let session = AVCaptureSession()
        session.sessionPreset = .hd1280x720
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return view }
        session.addInput(input)
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = UIScreen.main.bounds
        view.layer.addSublayer(layer)
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
