import SwiftUI

struct ContentView: View {
    @StateObject private var data = DataService()

    var body: some View {
        NavigationSplitView {
            List {
                NavigationLink("總覽儀表板") { DashboardView().environmentObject(data) }
                NavigationLink("大小事數據") { StatsView().environmentObject(data) }
                NavigationLink("班群通知") { NoticesView().environmentObject(data) }
                NavigationLink("免費遊戲") { GamesView().environmentObject(data) }
                NavigationLink("課表與考試") { ScheduleView().environmentObject(data) }
                NavigationLink("讀書計時") { FocusTimerView() }
                NavigationLink("車牌辨識") { PlateDetectView() }
                NavigationLink("物體辨識") { ObjectDetectView() }
                NavigationLink("星空衛星") { SkySatelliteView() }
                NavigationLink("即時情報") { LiveIntelView() }
            }
            .navigationTitle("MuMuPad")
        } detail: {
            DashboardView().environmentObject(data)
        }
    }
}
