import SwiftUI
import UserNotifications

struct GamesView: View {
    @EnvironmentObject var data: DataService

    var body: some View {
        List(data.freeGames) { game in
            VStack(alignment: .leading, spacing: 6) {
                Text(game.title).font(.headline)
                Text(game.note).font(.subheadline).foregroundStyle(.secondary)
                Text("截止：\(game.deadline.formatted(date: .abbreviated, time: .shortened))")
                Button("截止前一天提醒我") { scheduleReminder(game) }
            }
            .padding(.vertical, 4)
        }
        .navigationTitle("免費遊戲")
    }

    private func scheduleReminder(_ game: FreeGame) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "免費遊戲快截止"
            content.body = "\(game.title) 明天截止，記得領（結帳 $0 才領）"
            let fire = Calendar.current.date(byAdding: .day, value: -1, to: game.deadline) ?? game.deadline
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            center.add(UNNotificationRequest(identifier: game.id.uuidString, content: content, trigger: trigger))
        }
    }
}
