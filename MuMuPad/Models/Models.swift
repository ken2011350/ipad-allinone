import Foundation

struct SocialStats: Codable {
    var igViews: Int = 713
    var igReelsViews: Int = 399
    var threadsViews: Int = 4341
    var threadsLikes: Int = 16
    var followersNote: String = "粉絲轉換是瓶頸"
    var updatedAt: Date = Date()
}

struct ClassNotice: Identifiable, Codable {
    var id = UUID()
    var date: String
    var items: [String]
}

struct Exam: Identifiable {
    var id = UUID()
    var title: String
    var date: Date
}

struct FreeGame: Identifiable {
    var id = UUID()
    var title: String
    var deadline: Date
    var note: String
}
