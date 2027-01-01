import SwiftUI

struct ScheduleView: View {
    @EnvironmentObject var data: DataService

    var body: some View {
        List {
            Section("課表（新興高中）") {
                LabeledContent("週一、二、四、五", value: "07:10–17:30")
                LabeledContent("週三", value: "07:10–13:00")
            }
            Section("考試倒數") {
                ForEach(data.exams) { exam in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(exam.title)
                            Text(exam.date.formatted(date: .abbreviated, time: .omitted))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(daysLeft(exam.date)).bold()
                    }
                }
            }
        }
        .navigationTitle("課表與考試")
    }

    private func daysLeft(_ date: Date) -> String {
        let d = Calendar.current.dateComponents([.day], from: Date(), to: date).day ?? 0
        return d >= 0 ? "剩 \(d) 天" : "已過"
    }
}
