import SwiftUI

// 即時情報：公開免 key 資料，自動刷新，來源與更新時間標示，失敗誠實顯示
// 設計：Apple 風深色玻璃擬態（atmospheric_glass_design 原則：半透明材質、細邊框、留白層次）
//       彩虹流動標題、數字跳動動畫、卡片進場動畫
struct LiveIntelView: View {
    @StateObject private var store = IntelStore()
    @State private var appeared = false
    private let timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.05, blue: 0.12),
                                    Color(red: 0.08, green: 0.04, blue: 0.16),
                                    Color.black],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    RainbowTitle(text: "即時情報")
                    Text("公開資料即時更新・每 60 秒自動刷新・上次 \(store.lastRefresh?.formatted(date: .omitted, time: .standard) ?? "載入中")")
                        .font(.caption).foregroundStyle(.white.opacity(0.6))

                    section("🌦 桃園天氣・空氣・紫外線", source: "Open-Meteo", state: store.weather) { w in
                        bigNumber("\(w.temp, specifier: "%.1f")°C", sub: "體感 \(String(format: "%.1f", w.feels))°C・濕度 \(w.humidity)%・風速 \(String(format: "%.1f", w.wind)) km/h・降雨機率 \(w.rainProb)%")
                        Text("AQI（US）\(w.aqi.map(String.init) ?? "—")・PM2.5 \(w.pm25.map { String(format: "%.1f", $0) } ?? "—") μg/m³・紫外線指數 \(w.uv.map { String(format: "%.1f", $0) } ?? "—")")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                    }

                    section("📡 雷達回波", source: "RainViewer", state: store.radar) { r in
                        Text("最新雷達幀 \(r.timeText)").font(.subheadline)
                        AsyncImage(url: r.tileURL) { img in
                            img.resizable().scaledToFit()
                        } placeholder: {
                            ProgressView().frame(height: 180)
                        }
                        .frame(maxWidth: 420)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        Text("台灣周邊回波圖磚（藍綠為雨區）").font(.caption).foregroundStyle(.white.opacity(0.6))
                    }

                    section("✈️ 即時航班（台灣空域）", source: "OpenSky Network", state: store.flights) { flights in
                        Text("空域內 \(flights.count) 架").font(.headline)
                        ForEach(flights.prefix(12)) { f in
                            HStack {
                                Text(f.callsign).font(.subheadline.bold()).frame(width: 110, alignment: .leading)
                                Text("高度 \(f.altitudeText)").font(.caption)
                                Text("速度 \(f.speedText)").font(.caption)
                                Text("航向 \(f.headingText)").font(.caption)
                                Spacer()
                                Text(f.origin).font(.caption).foregroundStyle(.white.opacity(0.6))
                            }
                        }
                        if flights.isEmpty { Text("目前空域內無回報航班").font(.subheadline) }
                    }

                    section("🚢 船舶 AIS", source: "—", state: store.ships) { _ in
                        Text("暫無資料").font(.subheadline)
                    }

                    section("🌍 地震（近 24 小時 M4.5+）", source: "USGS", state: store.quakes) { quakes in
                        ForEach(quakes.prefix(8)) { q in
                            HStack {
                                Text("M\(q.mag, specifier: "%.1f")").font(.subheadline.bold())
                                    .foregroundStyle(q.mag >= 6 ? .red : .orange)
                                    .frame(width: 58, alignment: .leading)
                                Text(q.place).font(.subheadline).lineLimit(1)
                                Spacer()
                                Text(q.timeText).font(.caption).foregroundStyle(.white.opacity(0.6))
                            }
                        }
                        if quakes.isEmpty { Text("近 24 小時無 M4.5 以上地震").font(.subheadline) }
                    }

                    section("📰 即時新聞", source: "BBC 中文 RSS", state: store.news) { items in
                        ForEach(items.prefix(10), id: \.self) { title in
                            HStack(alignment: .top, spacing: 8) {
                                Circle().fill(.cyan).frame(width: 6, height: 6).padding(.top, 6)
                                Text(title).font(.subheadline)
                            }
                        }
                    }

                    section("💹 行情", source: "CoinGecko・Stooq", state: store.market) { m in
                        ForEach(m) { row in
                            HStack {
                                Text(row.name).font(.subheadline.bold()).frame(width: 130, alignment: .leading)
                                Text(row.price).font(.subheadline.monospacedDigit())
                                Spacer()
                                Text(row.change).font(.subheadline.bold())
                                    .foregroundStyle(row.up ? .green : .red)
                            }
                        }
                    }

                    section("🌊 潮汐（桃園外海海平面）", source: "Open-Meteo Marine", state: store.tide) { t in
                        bigNumber("\(t.height, specifier: "%.2f") m", sub: "目前海平面高度（模式估算）・\(t.timeText)")
                    }

                    section("🌌 太陽風・極光 Kp 指數", source: "NOAA SWPC", state: store.kp) { k in
                        bigNumber("Kp \(k.value, specifier: "%.2f")", sub: k.note + "・" + k.timeText)
                    }

                    section("☄️ 近地小行星（今日）", source: "NASA NeoWs", state: store.asteroids) { list in
                        ForEach(list.prefix(6)) { a in
                            HStack {
                                Text(a.name).font(.subheadline).lineLimit(1)
                                Spacer()
                                Text(a.detail).font(.caption).foregroundStyle(.white.opacity(0.7))
                            }
                        }
                        if list.isEmpty { Text("今日無近地小行星紀錄").font(.subheadline) }
                    }

                    section("⚡ 台電備轉容量", source: "台電公開資料", state: store.power) { p in
                        bigNumber(p.headline, sub: p.detail)
                    }
                }
                .padding(20)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 18)
            }
        }
        .navigationTitle("即時情報")
        .task {
            withAnimation(.spring(duration: 0.7)) { appeared = true }
            await store.refreshAll()
        }
        .onReceive(timer) { _ in Task { await store.refreshAll() } }
        .refreshable { await store.refreshAll() }
    }

    private func bigNumber(_ text: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.system(size: 34, weight: .bold, design: .rounded))
                .contentTransition(.numericText())
                .animation(.spring(duration: 0.6), value: text)
            Text(sub).font(.subheadline).foregroundStyle(.white.opacity(0.75))
        }
    }

    @ViewBuilder
    private func section<T, Content: View>(_ title: String, source: String,
                                           state: LoadState<T>,
                                           @ViewBuilder content: @escaping (T) -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline).foregroundStyle(.white)
                Spacer()
                Text("來源 \(source)").font(.caption2).foregroundStyle(.white.opacity(0.5))
            }
            switch state {
            case .loading:
                HStack(spacing: 8) { ProgressView(); Text("載入中…").font(.subheadline).foregroundStyle(.white.opacity(0.7)) }
            case .failed(let message):
                Text("目前不可用：\(message)").font(.subheadline).foregroundStyle(.orange)
            case .loaded(let value, let at):
                content(value)
                Text("更新 \(at.formatted(date: .omitted, time: .standard))")
                    .font(.caption2).foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }
}

// 彩虹流動字（ken 偏好：彩虹字要動起來）
struct RainbowTitle: View {
    let text: String
    @State private var phase: CGFloat = 0
    var body: some View {
        Text(text)
            .font(.system(size: 38, weight: .heavy, design: .rounded))
            .foregroundStyle(
                LinearGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red],
                               startPoint: UnitPoint(x: phase, y: 0.5),
                               endPoint: UnitPoint(x: phase + 1, y: 0.5)))
            .onAppear {
                withAnimation(.linear(duration: 4).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}

enum LoadState<T> {
    case loading
    case loaded(T, Date)
    case failed(String)
}

// MARK: - 資料模型
struct WeatherInfo { var temp: Double; var feels: Double; var humidity: Int; var wind: Double; var rainProb: Int; var aqi: Int?; var pm25: Double?; var uv: Double? }
struct RadarInfo { var timeText: String; var tileURL: URL? }
struct Flight: Identifiable { var id: String; var callsign: String; var altitudeText: String; var speedText: String; var headingText: String; var origin: String }
struct Quake: Identifiable { var id: String; var mag: Double; var place: String; var timeText: String }
struct MarketRow: Identifiable { var id: String; var name: String; var price: String; var change: String; var up: Bool }
struct TideInfo { var height: Double; var timeText: String }
struct KpInfo { var value: Double; var note: String; var timeText: String }
struct Asteroid: Identifiable { var id: String; var name: String; var detail: String }
struct PowerInfo { var headline: String; var detail: String }

// MARK: - 抓取（全部公開免 key；失敗誠實標示，不用假資料）
@MainActor
final class IntelStore: ObservableObject {
    @Published var weather: LoadState<WeatherInfo> = .loading
    @Published var radar: LoadState<RadarInfo> = .loading
    @Published var flights: LoadState<[Flight]> = .loading
    @Published var ships: LoadState<Bool> = .failed("船舶 AIS 即時資料無公開免 key 來源（需註冊服務商），暫不提供，不以假資料冒充")
    @Published var quakes: LoadState<[Quake]> = .loading
    @Published var news: LoadState<[String]> = .loading
    @Published var market: LoadState<[MarketRow]> = .loading
    @Published var tide: LoadState<TideInfo> = .loading
    @Published var kp: LoadState<KpInfo> = .loading
    @Published var asteroids: LoadState<[Asteroid]> = .loading
    @Published var power: LoadState<PowerInfo> = .loading
    @Published var lastRefresh: Date?

    func refreshAll() async {
        async let a: Void = loadWeather()
        async let b: Void = loadRadar()
        async let c: Void = loadFlights()
        async let d: Void = loadQuakes()
        async let e: Void = loadNews()
        async let f: Void = loadMarket()
        async let g: Void = loadTide()
        async let h: Void = loadKp()
        async let i: Void = loadAsteroids()
        async let j: Void = loadPower()
        _ = await (a, b, c, d, e, f, g, h, i, j)
        lastRefresh = Date()
    }

    private func json(_ urlString: String) async throws -> Any {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("MuMuPad/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "HTTP", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private func text(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("MuMuPad/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "HTTP", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private func loadWeather() async {
        do {
            let obj = try await json("https://api.open-meteo.com/v1/forecast?latitude=24.99&longitude=121.30&current=temperature_2m,apparent_temperature,relative_humidity_2m,wind_speed_10m&hourly=precipitation_probability,uv_index&forecast_days=1&timezone=Asia%2FTaipei") as? [String: Any]
            guard let current = obj?["current"] as? [String: Any],
                  let temp = num(current["temperature_2m"]) else { throw URLError(.cannotParseResponse) }
            let hour = Calendar.current.component(.hour, from: Date())
            let hourly = obj?["hourly"] as? [String: Any]
            let rain = (hourly?["precipitation_probability"] as? [Any]).flatMap { $0.indices.contains(hour) ? num($0[hour]) : nil } ?? 0
            let uv = (hourly?["uv_index"] as? [Any]).flatMap { $0.indices.contains(hour) ? num($0[hour]) : nil }
            var aqi: Int?; var pm25: Double?
            if let air = try? await json("https://air-quality-api.open-meteo.com/v1/air-quality?latitude=24.99&longitude=121.30&current=us_aqi,pm2_5") as? [String: Any],
               let cur = air["current"] as? [String: Any] {
                aqi = num(cur["us_aqi"]).map(Int.init)
                pm25 = num(cur["pm2_5"])
            }
            weather = .loaded(WeatherInfo(temp: temp,
                                          feels: num(current["apparent_temperature"]) ?? temp,
                                          humidity: Int(num(current["relative_humidity_2m"]) ?? 0),
                                          wind: num(current["wind_speed_10m"]) ?? 0,
                                          rainProb: Int(rain), aqi: aqi, pm25: pm25, uv: uv), Date())
        } catch { weather = .failed(error.localizedDescription) }
    }

    private func loadRadar() async {
        do {
            let obj = try await json("https://api.rainviewer.com/public/weather-maps.json") as? [String: Any]
            guard let host = obj?["host"] as? String,
                  let radarObj = obj?["radar"] as? [String: Any],
                  let past = radarObj["past"] as? [[String: Any]],
                  let last = past.last,
                  let path = last["path"] as? String,
                  let time = num(last["time"]) else { throw URLError(.cannotParseResponse) }
            let date = Date(timeIntervalSince1970: time)
            // 台灣圖磚 z=6 x=53 y=27
            let tile = URL(string: "\(host)\(path)/512/6/53/27/2/1_1.png")
            radar = .loaded(RadarInfo(timeText: date.formatted(date: .omitted, time: .shortened), tileURL: tile), Date())
        } catch { radar = .failed(error.localizedDescription) }
    }

    private func loadFlights() async {
        do {
            let obj = try await json("https://opensky-network.org/api/states/all?lamin=21.5&lomin=118.5&lamax=25.8&lomax=122.8") as? [String: Any]
            let states = obj?["states"] as? [[Any]] ?? []
            let flights: [Flight] = states.compactMap { s in
                guard s.count > 10 else { return nil }
                let callsign = (s[1] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
                let origin = s[2] as? String ?? ""
                let alt = num(s[7]) ?? num(s[13])
                let vel = num(s[9])
                let heading = num(s[10])
                return Flight(id: (s[0] as? String) ?? UUID().uuidString,
                              callsign: callsign.isEmpty ? "（無呼號）" : callsign,
                              altitudeText: alt.map { "\(Int($0)) m" } ?? "—",
                              speedText: vel.map { "\(Int($0 * 3.6)) km/h" } ?? "—",
                              headingText: heading.map { "\(Int($0))°" } ?? "—",
                              origin: origin)
            }
            self.flights = .loaded(flights, Date())
        } catch { flights = .failed("OpenSky 連不上或額度限制（\(error.localizedDescription)）") }
    }

    private func loadQuakes() async {
        do {
            let obj = try await json("https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/4.5_day.geojson") as? [String: Any]
            let features = obj?["features"] as? [[String: Any]] ?? []
            let quakes: [Quake] = features.compactMap { f in
                guard let props = f["properties"] as? [String: Any],
                      let mag = num(props["mag"]) else { return nil }
                let time = num(props["time"]).map { Date(timeIntervalSince1970: $0 / 1000) }
                return Quake(id: (f["id"] as? String) ?? UUID().uuidString, mag: mag,
                             place: props["place"] as? String ?? "未知地點",
                             timeText: time?.formatted(date: .omitted, time: .shortened) ?? "")
            }.sorted { $0.mag > $1.mag }
            self.quakes = .loaded(quakes, Date())
        } catch { quakes = .failed(error.localizedDescription) }
    }

    private func loadNews() async {
        do {
            let xml = try await text("https://feeds.bbci.co.uk/zhongwen/trad/rss.xml")
            var titles: [String] = []
            let pattern = "<item>[\\s\\S]*?<title>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</title>"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(xml.startIndex..., in: xml)
                for match in regex.matches(in: xml, range: range) {
                    if let r = Range(match.range(at: 1), in: xml) {
                        let t = String(xml[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { titles.append(t) }
                    }
                }
            }
            if titles.isEmpty { throw URLError(.cannotParseResponse) }
            news = .loaded(titles, Date())
        } catch { news = .failed(error.localizedDescription) }
    }

    private func loadMarket() async {
        var rows: [MarketRow] = []
        var errors: [String] = []
        do {
            let obj = try await json("https://api.coingecko.com/api/v3/simple/price?ids=bitcoin,ethereum,solana&vs_currencies=usd&include_24hr_change=true") as? [String: Any]
            for (id, name) in [("bitcoin", "BTC 比特幣"), ("ethereum", "ETH 以太幣"), ("solana", "SOL")] {
                if let entry = obj?[id] as? [String: Any], let price = num(entry["usd"]) {
                    let change = num(entry["usd_24h_change"]) ?? 0
                    rows.append(MarketRow(id: id, name: name,
                                          price: "US$\(price.formatted(.number.precision(.fractionLength(price < 10 ? 3 : 2))))",
                                          change: "\(change >= 0 ? "+" : "")\(String(format: "%.2f", change))%",
                                          up: change >= 0))
                }
            }
        } catch { errors.append("加密貨幣 \(error.localizedDescription)") }
        // 股市：Stooq 公開 CSV（台股加權 ^TWII、美股 AAPL）
        for (symbol, name) in [("%5ETWII", "台股加權"), ("aapl.us", "Apple AAPL")] {
            do {
                let csv = try await text("https://stooq.com/q/l/?s=\(symbol)&f=sd2t2ohlcv&h&e=csv")
                let lines = csv.split(separator: "\n")
                if lines.count > 1 {
                    let cols = lines[1].split(separator: ",").map(String.init)
                    if cols.count >= 7, let open = Double(cols[3]), let close = Double(cols[6]), open > 0 {
                        let change = (close - open) / open * 100
                        rows.append(MarketRow(id: symbol, name: name,
                                              price: close.formatted(.number.precision(.fractionLength(2))),
                                              change: "\(change >= 0 ? "+" : "")\(String(format: "%.2f", change))%",
                                              up: change >= 0))
                    }
                }
            } catch { errors.append("\(name) \(error.localizedDescription)") }
        }
        if rows.isEmpty {
            market = .failed(errors.joined(separator: "；"))
        } else {
            market = .loaded(rows, Date())
        }
    }

    private func loadTide() async {
        do {
            let obj = try await json("https://marine-api.open-meteo.com/v1/marine?latitude=25.1&longitude=121.0&hourly=sea_level_height_msl&forecast_days=1&timezone=Asia%2FTaipei") as? [String: Any]
            let hourly = obj?["hourly"] as? [String: Any]
            let heights = hourly?["sea_level_height_msl"] as? [Any] ?? []
            let hour = Calendar.current.component(.hour, from: Date())
            guard heights.indices.contains(hour), let h = num(heights[hour]) else {
                throw URLError(.cannotParseResponse)
            }
            tide = .loaded(TideInfo(height: h, timeText: "\(hour):00 模式值"), Date())
        } catch { tide = .failed(error.localizedDescription) }
    }

    private func loadKp() async {
        do {
            let arr = try await json("https://services.swpc.noaa.gov/products/noaa-planetary-k-index.json") as? [[String: Any]]
            guard let last = arr?.last, let kpValue = num(last["Kp"]) else {
                throw URLError(.cannotParseResponse)
            }
            let note: String
            switch kpValue {
            case ..<3: note = "地磁平靜"
            case ..<5: note = "地磁擾動，極光需高緯度"
            case ..<7: note = "地磁風暴，中緯度有機會見極光"
            default: note = "強地磁風暴"
            }
            kp = .loaded(KpInfo(value: kpValue, note: note,
                                timeText: (last["time_tag"] as? String) ?? ""), Date())
        } catch { kp = .failed(error.localizedDescription) }
    }

    private func loadAsteroids() async {
        do {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.timeZone = TimeZone(identifier: "Asia/Taipei")
            let today = formatter.string(from: Date())
            let obj = try await json("https://api.nasa.gov/neo/rest/v1/feed?start_date=\(today)&end_date=\(today)&api_key=DEMO_KEY") as? [String: Any]
            let byDate = obj?["near_earth_objects"] as? [String: Any]
            let list = (byDate?[today] as? [[String: Any]]) ?? []
            let asteroids: [Asteroid] = list.compactMap { a in
                guard let name = a["name"] as? String else { return nil }
                let approach = (a["close_approach_data"] as? [[String: Any]])?.first
                let distKm = num((approach?["miss_distance"] as? [String: Any])?["kilometers"] as? String)
                    ?? Double((approach?["miss_distance"] as? [String: Any])?["kilometers"] as? String ?? "")
                let velKmh = Double((approach?["relative_velocity"] as? [String: Any])?["kilometers_per_hour"] as? String ?? "")
                var detail = ""
                if let d = distKm { detail += "距離 \(Int(d / 10000)) 萬 km" }
                if let v = velKmh { detail += "・速度 \(Int(v)) km/h" }
                if (a["is_potentially_hazardous_asteroid"] as? Bool) == true { detail += "・潛在威脅" }
                return Asteroid(id: (a["id"] as? String) ?? UUID().uuidString, name: name, detail: detail)
            }
            self.asteroids = .loaded(asteroids, Date())
        } catch { asteroids = .failed("NASA DEMO_KEY 額度或網路問題（\(error.localizedDescription)）") }
    }

    private func loadPower() async {
        do {
            // 台電公開備轉容量 JSON（路徑可能變動，失敗誠實顯示）
            let obj = try await json("https://www.taipower.com.tw/d006/loadGraph/loadGraph/data/loadpara.json") as? [String: Any]
            guard let records = obj?["records"] as? [[String: Any]], let first = records.first else {
                throw URLError(.cannotParseResponse)
            }
            let reserve = first["curr_load"] as? String ?? ""
            let rate = first["curr_util_rate"] as? String ?? ""
            let supply = first["real_hr_maxi_sply_capacity"] as? String ?? ""
            if reserve.isEmpty && supply.isEmpty { throw URLError(.cannotParseResponse) }
            power = .loaded(PowerInfo(headline: supply.isEmpty ? "供電資訊" : "最大供電 \(supply) 萬瓩",
                                      detail: "目前負載 \(reserve) 萬瓩・使用率 \(rate)%"), Date())
        } catch { power = .failed("台電公開資料連不上（\(error.localizedDescription)）") }
    }
}
