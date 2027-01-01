import SwiftUI
import MapKit

// 星空圖（天文公式近似）＋ ISS 即時位置（wheretheiss.at 公開免 key）
struct SkySatelliteView: View {
    @State private var flowing = false
    @State private var flowOffset: TimeInterval = 0
    @State private var iss: ISSPosition?
    @State private var issTrail: [CLLocationCoordinate2D] = []
    @State private var issError: String?
    @State private var issUpdated: Date?
    @State private var countdown = 10
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    struct ISSPosition: Decodable {
        let latitude: Double
        let longitude: Double
        let altitude: Double
        let velocity: Double
        let visibility: String
        let timestamp: Double
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.02, green: 0.03, blue: 0.10),
                                    Color(red: 0.07, green: 0.03, blue: 0.15),
                                    Color.black],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    RainbowTitle(text: "星空衛星")
                    skySection
                    issSection
                }
                .padding()
            }
        }
        .foregroundStyle(.white)
        .navigationTitle("星空衛星")
        .task { await refreshISS() }
        .onReceive(timer) { _ in
            if flowing { flowOffset += 600 } // 每秒流動 10 分鐘
            countdown -= 1
            if countdown <= 0 {
                countdown = 10
                Task { await refreshISS() }
            }
        }
    }

    // MARK: 星空
    private var skyDate: Date { Date().addingTimeInterval(flowOffset) }

    private var skySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("桃園星空").font(.title3.bold())
                Spacer()
                Toggle("時間流動", isOn: $flowing).labelsHidden()
                Text(flowing ? "流動中" : "即時").font(.subheadline).foregroundStyle(.secondary)
                if flowOffset != 0 {
                    Button("回現在") { flowOffset = 0 }
                }
            }
            Canvas { ctx, size in
                drawSky(ctx: ctx, size: size, date: skyDate)
            }
            .frame(height: 380)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 16))
            let sun = Astro.sunPosition(date: skyDate)
            let moon = Astro.moonPosition(date: skyDate)
            Text("太陽高度 \(Int(sun.altitude))°・方位 \(Int(sun.azimuth))°　月亮高度 \(Int(moon.altitude))°・方位 \(Int(moon.azimuth))°　月相 \(Astro.moonPhaseName(date: skyDate))（照亮 \(Int(Astro.moonIllumination(date: skyDate) * 100))%）")
                .font(.subheadline)
            Text("顯示時間 \(skyDate.formatted(date: .abbreviated, time: .shortened))・座標 24.99°N 121.30°E・天文公式近似，非精密星曆")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func drawSky(ctx: GraphicsContext, size: CGSize, date: Date) {
        // 背景星點（固定偽隨機，sin 雜湊避免捕獲變數修改）
        func hash(_ i: Int, _ salt: Double) -> Double {
            let v = sin(Double(i) * 127.1 + salt * 311.7) * 43758.5453
            return v - floor(v)
        }
        for i in 0..<220 {
            let p = CGPoint(x: hash(i, 1) * size.width, y: hash(i, 2) * size.height)
            let r = 0.6 + hash(i, 3) * 1.4
            ctx.fill(Path(ellipseIn: CGRect(x: p.x, y: p.y, width: r, height: r)),
                     with: .color(.white.opacity(0.35 + hash(i, 4) * 0.6)))
        }
        // 地平線與方位
        let horizonY = size.height * 0.92
        var horizon = Path()
        horizon.move(to: CGPoint(x: 0, y: horizonY))
        horizon.addLine(to: CGPoint(x: size.width, y: horizonY))
        ctx.stroke(horizon, with: .color(.white.opacity(0.25)), lineWidth: 1)
        for (label, az) in [("北", 0.0), ("東", 90.0), ("南", 180.0), ("西", 270.0)] {
            let x = az / 360.0 * size.width
            ctx.draw(Text(label).font(.caption).foregroundColor(.white.opacity(0.7)),
                     at: CGPoint(x: x + 10, y: horizonY + 12))
        }
        func project(alt: Double, az: Double) -> CGPoint {
            let x = az / 360.0 * size.width
            let y = horizonY - (alt / 90.0) * (horizonY - 14)
            return CGPoint(x: x, y: y)
        }
        // 星座
        for constellation in Astro.constellations {
            var points: [CGPoint] = []
            for star in constellation.stars {
                let h = Astro.horizontal(raHours: star.ra, decDeg: star.dec, date: date)
                if h.altitude > -5 { points.append(project(alt: max(h.altitude, 0), az: h.azimuth)) }
            }
            if points.count > 1 {
                var line = Path()
                line.move(to: points[0])
                for p in points.dropFirst() { line.addLine(to: p) }
                ctx.stroke(line, with: .color(.cyan.opacity(0.45)), lineWidth: 1)
            }
            for p in points {
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2.2, y: p.y - 2.2, width: 4.4, height: 4.4)),
                         with: .color(.white))
            }
            if let first = points.first {
                ctx.draw(Text(constellation.name).font(.caption2).foregroundColor(.cyan.opacity(0.9)),
                         at: CGPoint(x: first.x + 26, y: first.y - 8))
            }
        }
        // 太陽
        let sun = Astro.sunPosition(date: date)
        if sun.altitude > -8 {
            let p = project(alt: max(sun.altitude, 0), az: sun.azimuth)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 13, y: p.y - 13, width: 26, height: 26)),
                     with: .color(.yellow.opacity(0.9)))
            ctx.draw(Text("太陽").font(.caption).foregroundColor(.yellow),
                     at: CGPoint(x: p.x, y: p.y - 22))
        }
        // 月亮（依月相畫陰影）
        let moon = Astro.moonPosition(date: date)
        if moon.altitude > -5 {
            let p = project(alt: max(moon.altitude, 0), az: moon.azimuth)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20)),
                     with: .color(.white.opacity(0.95)))
            let illum = Astro.moonIllumination(date: date)
            let shadowW = 20 * (1 - illum)
            if shadowW > 1 {
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 10, y: p.y - 10, width: shadowW, height: 20)),
                         with: .color(.black.opacity(0.85)))
            }
            ctx.draw(Text("月亮").font(.caption).foregroundColor(.white),
                     at: CGPoint(x: p.x, y: p.y - 18))
        }
    }

    // MARK: ISS
    private var issSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ISS 國際太空站即時位置").font(.title3.bold())
                Spacer()
                Text("\(countdown) 秒後更新").font(.caption).foregroundStyle(.secondary)
            }
            if let iss {
                Map(initialPosition: .region(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: iss.latitude, longitude: iss.longitude),
                    span: MKCoordinateSpan(latitudeDelta: 60, longitudeDelta: 90)))) {
                    Marker("ISS", systemImage: "airplane",
                           coordinate: CLLocationCoordinate2D(latitude: iss.latitude, longitude: iss.longitude))
                    if issTrail.count > 1 {
                        MapPolyline(coordinates: issTrail).stroke(.orange, lineWidth: 2)
                    }
                    Marker("桃園", coordinate: CLLocationCoordinate2D(latitude: 24.99, longitude: 121.30))
                }
                .frame(height: 340)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                Text("緯度 \(String(format: "%.2f", iss.latitude))°・經度 \(String(format: "%.2f", iss.longitude))°・高度 \(Int(iss.altitude)) km・速度 \(Int(iss.velocity)) km/h・\(iss.visibility == "daylight" ? "日照區" : "地球陰影區")")
                    .font(.subheadline)
            } else if let issError {
                Text("抓不到 ISS 資料：\(issError)").foregroundStyle(.red)
                Text("範例（非即時）：ISS 約每 93 分鐘繞地球一圈，高度約 420 km。").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView("載入 ISS 位置…")
            }
            Text("來源 wheretheiss.at 公開 API・更新 \(issUpdated?.formatted(date: .omitted, time: .standard) ?? "—")・軌道線為前後約 45 分鐘推算點")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func refreshISS() async {
        do {
            let url = URL(string: "https://api.wheretheiss.at/v1/satellites/25544")!
            let (data, _) = try await URLSession.shared.data(from: url)
            iss = try JSONDecoder().decode(ISSPosition.self, from: data)
            issError = nil
            issUpdated = Date()
            // 軌道線：前後各取樣
            let now = Int(Date().timeIntervalSince1970)
            let stamps = stride(from: now - 2700, through: now + 2700, by: 600).map(String.init).joined(separator: ",")
            if let trailURL = URL(string: "https://api.wheretheiss.at/v1/satellites/25544/positions?timestamps=\(stamps)"),
               let (tData, _) = try? await URLSession.shared.data(from: trailURL),
               let positions = try? JSONDecoder().decode([ISSPosition].self, from: tData) {
                issTrail = positions.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            }
        } catch {
            issError = error.localizedDescription
        }
    }
}

// MARK: - 天文近似計算（桃園 24.99N 121.30E）
enum Astro {
    static let lat = 24.99
    static let lon = 121.30

    static func julianDay(_ date: Date) -> Double {
        date.timeIntervalSince1970 / 86400.0 + 2440587.5
    }

    /// 地方恆星時（小時）
    static func localSiderealHours(_ date: Date) -> Double {
        let jd = julianDay(date)
        let t = (jd - 2451545.0) / 36525.0
        var gmst = 280.46061837 + 360.98564736629 * (jd - 2451545.0)
            + 0.000387933 * t * t - t * t * t / 38710000.0
        gmst = gmst.truncatingRemainder(dividingBy: 360)
        if gmst < 0 { gmst += 360 }
        return (gmst + lon) / 15.0
    }

    /// 赤經赤緯 -> 高度/方位（度，方位自北順時針）
    static func horizontal(raHours: Double, decDeg: Double, date: Date) -> (altitude: Double, azimuth: Double) {
        let lst = localSiderealHours(date)
        var ha = (lst - raHours) * 15.0
        ha = ha.truncatingRemainder(dividingBy: 360)
        if ha > 180 { ha -= 360 }
        if ha < -180 { ha += 360 }
        let haR = ha * .pi / 180, decR = decDeg * .pi / 180, latR = lat * .pi / 180
        let sinAlt = sin(decR) * sin(latR) + cos(decR) * cos(latR) * cos(haR)
        let alt = asin(max(-1, min(1, sinAlt)))
        let cosAz = (sin(decR) - sin(alt) * sin(latR)) / (cos(alt) * cos(latR) + 1e-9)
        var az = acos(max(-1, min(1, cosAz))) * 180 / .pi
        if ha > 0 { az = 360 - az }
        return (alt * 180 / .pi, az)
    }

    static func sunPosition(date: Date) -> (altitude: Double, azimuth: Double) {
        let jd = julianDay(date)
        let n = jd - 2451545.0
        let l = (280.460 + 0.9856474 * n).truncatingRemainder(dividingBy: 360)
        let g = (357.528 + 0.9856003 * n).truncatingRemainder(dividingBy: 360) * .pi / 180
        let lambda = (l + 1.915 * sin(g) + 0.020 * sin(2 * g)) * .pi / 180
        let epsilon = 23.439 * .pi / 180
        let ra = atan2(cos(epsilon) * sin(lambda), cos(lambda)) * 12 / .pi
        let dec = asin(sin(epsilon) * sin(lambda)) * 180 / .pi
        return horizontal(raHours: ra < 0 ? ra + 24 : ra, decDeg: dec, date: date)
    }

    static func moonPosition(date: Date) -> (altitude: Double, azimuth: Double) {
        // 簡化月球黃經模型（誤差數度，僅供觀賞）
        let jd = julianDay(date)
        let d = jd - 2451545.0
        let l = (218.316 + 13.176396 * d).truncatingRemainder(dividingBy: 360)
        let m = (134.963 + 13.064993 * d).truncatingRemainder(dividingBy: 360) * .pi / 180
        let lambda = (l + 6.289 * sin(m)) * .pi / 180
        let epsilon = 23.439 * .pi / 180
        let ra = atan2(cos(epsilon) * sin(lambda), cos(lambda)) * 12 / .pi
        let dec = asin(sin(epsilon) * sin(lambda)) * 180 / .pi
        return horizontal(raHours: ra < 0 ? ra + 24 : ra, decDeg: dec, date: date)
    }

    static func moonAge(date: Date) -> Double {
        let knownNewMoon = 2451550.1 // 2000-01-06 新月
        let age = (julianDay(date) - knownNewMoon).truncatingRemainder(dividingBy: 29.53058867)
        return age < 0 ? age + 29.53058867 : age
    }

    static func moonIllumination(date: Date) -> Double {
        (1 - cos(2 * .pi * moonAge(date: date) / 29.53058867)) / 2
    }

    static func moonPhaseName(date: Date) -> String {
        switch moonAge(date: date) {
        case ..<1.8: return "新月"
        case ..<5.5: return "眉月"
        case ..<9.2: return "上弦月"
        case ..<12.9: return "盈凸月"
        case ..<16.6: return "滿月"
        case ..<20.3: return "虧凸月"
        case ..<24.0: return "下弦月"
        case ..<27.7: return "殘月"
        default: return "新月"
        }
    }

    struct Star { let ra: Double; let dec: Double }
    struct Constellation { let name: String; let stars: [Star] }

    static let constellations: [Constellation] = [
        Constellation(name: "獵戶座", stars: [
            Star(ra: 5.92, dec: 7.41), Star(ra: 5.42, dec: 6.35), Star(ra: 5.60, dec: -0.30),
            Star(ra: 5.68, dec: -1.20), Star(ra: 5.74, dec: -1.94), Star(ra: 5.24, dec: -8.20),
            Star(ra: 5.80, dec: -9.67)]),
        Constellation(name: "大熊座北斗七星", stars: [
            Star(ra: 11.06, dec: 61.75), Star(ra: 11.03, dec: 56.38), Star(ra: 11.90, dec: 53.69),
            Star(ra: 12.26, dec: 57.03), Star(ra: 12.90, dec: 55.96), Star(ra: 13.40, dec: 54.93),
            Star(ra: 13.79, dec: 49.31)]),
        Constellation(name: "仙后座", stars: [
            Star(ra: 0.15, dec: 59.15), Star(ra: 0.68, dec: 56.54), Star(ra: 0.95, dec: 60.72),
            Star(ra: 1.43, dec: 60.24), Star(ra: 1.91, dec: 63.67)]),
        Constellation(name: "天鵝座", stars: [
            Star(ra: 20.69, dec: 45.28), Star(ra: 20.37, dec: 40.26), Star(ra: 19.75, dec: 45.13),
            Star(ra: 20.77, dec: 33.97), Star(ra: 19.51, dec: 27.96)]),
        Constellation(name: "天蠍座", stars: [
            Star(ra: 16.09, dec: -19.81), Star(ra: 16.49, dec: -26.43), Star(ra: 16.84, dec: -34.29),
            Star(ra: 16.86, dec: -38.05), Star(ra: 17.56, dec: -37.10), Star(ra: 17.71, dec: -39.03)]),
        Constellation(name: "金牛座", stars: [
            Star(ra: 4.60, dec: 16.51), Star(ra: 4.33, dec: 15.63), Star(ra: 4.01, dec: 12.49),
            Star(ra: 3.79, dec: 24.11)]),
        Constellation(name: "雙子座", stars: [
            Star(ra: 7.58, dec: 31.89), Star(ra: 7.76, dec: 28.03), Star(ra: 7.35, dec: 21.98),
            Star(ra: 6.63, dec: 16.40)]),
        Constellation(name: "獅子座", stars: [
            Star(ra: 10.14, dec: 11.97), Star(ra: 10.33, dec: 19.84), Star(ra: 10.12, dec: 23.77),
            Star(ra: 11.24, dec: 20.52), Star(ra: 11.82, dec: 14.57)]),
    ]
}
