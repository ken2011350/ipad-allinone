import SwiftUI

struct FocusTimerView: View {
    @State private var minutes = 25
    @State private var remaining = 25 * 60
    @State private var running = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 24) {
            Text(timeString).font(.system(size: 72, weight: .bold, design: .rounded))
                .monospacedDigit()
            Stepper("專注 \(minutes) 分鐘", value: $minutes, in: 5...90, step: 5)
                .frame(maxWidth: 320)
                .onChange(of: minutes) { _, v in if !running { remaining = v * 60 } }
            HStack(spacing: 16) {
                Button(running ? "暫停" : "開始") { running.toggle() }
                    .buttonStyle(.borderedProminent)
                Button("重置") { running = false; remaining = minutes * 60 }
                    .buttonStyle(.bordered)
            }
        }
        .padding()
        .navigationTitle("讀書計時")
        .onReceive(timer) { _ in
            guard running, remaining > 0 else { return }
            remaining -= 1
            if remaining == 0 { running = false }
        }
    }

    private var timeString: String {
        String(format: "%02d:%02d", remaining / 60, remaining % 60)
    }
}
