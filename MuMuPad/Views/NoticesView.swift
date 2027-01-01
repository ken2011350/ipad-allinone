import SwiftUI

struct NoticesView: View {
    @EnvironmentObject var data: DataService

    var body: some View {
        List(data.notices) { notice in
            Section("📢 班級通知｜\(notice.date)") {
                ForEach(Array(notice.items.enumerated()), id: \.offset) { i, item in
                    Text("\(i + 1). \(item)")
                }
            }
        }
        .navigationTitle("班群通知")
        // 預留串接：LINE 統整（小老師群 19:30 統整）之後由 DataService 拉取
    }
}
