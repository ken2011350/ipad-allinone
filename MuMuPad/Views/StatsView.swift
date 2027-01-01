import SwiftUI

struct StatsView: View {
    @EnvironmentObject var data: DataService
    @State private var igInput = ""
    @State private var threadsInput = ""

    var body: some View {
        Form {
            Section("目前數據（本機範例）") {
                LabeledContent("IG 觀看", value: "\(data.stats.igViews)")
                LabeledContent("IG Reels 觀看", value: "\(data.stats.igReelsViews)")
                LabeledContent("Threads 觀看", value: "\(data.stats.threadsViews)")
                LabeledContent("Threads 讚", value: "\(data.stats.threadsLikes)")
                Text(data.stats.followersNote).foregroundStyle(.secondary)
            }
            Section("手動更新（之後接 API）") {
                TextField("IG 觀看", text: $igInput).keyboardType(.numberPad)
                TextField("Threads 觀看", text: $threadsInput).keyboardType(.numberPad)
                Button("更新") {
                    data.updateStats(igViews: Int(igInput) ?? data.stats.igViews,
                                     threadsViews: Int(threadsInput) ?? data.stats.threadsViews)
                }
            }
        }
        .navigationTitle("大小事數據")
    }
}
