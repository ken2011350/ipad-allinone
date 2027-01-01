import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var data: DataService

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260))], spacing: 16) {
                card("大小事 IG", "\(data.stats.igViews) 觀看", "Reels \(data.stats.igReelsViews)，98% 非粉絲")
                card("大小事 Threads", "\(data.stats.threadsViews) 觀看", "\(data.stats.threadsLikes) 讚")
                card("班群通知", data.notices.first?.date ?? "無", data.notices.first?.items.first ?? "")
                card("免費遊戲", data.freeGames.first?.title ?? "無", countdown(data.freeGames.first?.deadline))
                card("最近考試", data.exams.first?.title ?? "無", countdown(data.exams.first?.date))
                card("課表", "平日 07:10–17:30", "週三至 13:00")
            }
            .padding()
        }
        .navigationTitle("總覽")
    }

    private func card(_ title: String, _ big: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).foregroundStyle(.secondary)
            Text(big).font(.title2.bold())
            Text(sub).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func countdown(_ date: Date?) -> String {
        guard let date else { return "" }
        let days = Calendar.current.dateComponents([.day], from: Date(), to: date).day ?? 0
        return days >= 0 ? "剩 \(days) 天" : "已過期"
    }
}
