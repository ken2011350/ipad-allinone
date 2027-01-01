import Foundation

/// 資料服務：目前本機範例 + 手動更新，架構預留 API 串接。
/// 之後接大小事數據 / LINE 統整時，在這裡換成網路請求即可，View 不用改。
@MainActor
final class DataService: ObservableObject {
    @Published var stats = SocialStats()
    @Published var notices: [ClassNotice] = [
        ClassNotice(date: "12/31（四）", items: [
            "星期一（1/4）數學要考 2-4～3-3，並請繳交數學訂正。",
            "1/6（三）考英文課本第 7 課考卷。"
        ])
    ]
    @Published var exams: [Exam] = [
        Exam(title: "數學 2-4～3-3＋繳交訂正", date: DataService.date(2027, 1, 4)),
        Exam(title: "英文課本第 7 課考卷", date: DataService.date(2027, 1, 6))
    ]
    @Published var freeGames: [FreeGame] = [
        FreeGame(title: "PAYDAY 3（Epic 神秘遊戲）",
                 deadline: DataService.date(2027, 1, 8),
                 note: "免費領取至 2027-01-08 凌晨（台北時間），結帳 $0 才領")
    ]

    static func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = 8
        c.timeZone = TimeZone(identifier: "Asia/Taipei")
        return Calendar(identifier: .gregorian).date(from: c) ?? Date()
    }

    /// 手動更新大小事數據（之後可改 API）
    func updateStats(igViews: Int, threadsViews: Int) {
        stats.igViews = igViews
        stats.threadsViews = threadsViews
        stats.updatedAt = Date()
    }
}
