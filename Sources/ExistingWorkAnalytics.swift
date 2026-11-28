import CoreGraphics
import Foundation

struct ExistingWorkDistributionDatum: Identifiable, Equatable {
    let id: String
    let label: String
    let count: Int
}

enum ExistingWorkAnalytics {
    static func categories(for works: [ExistingWork]) -> [ExistingWorkDistributionDatum] {
        ExistingWorkType.allCases.flatMap { type -> [ExistingWorkDistributionDatum] in
            if type == .patent {
                var patentItems = PatentType.allCases.compactMap { patentType -> ExistingWorkDistributionDatum? in
                    let count = works.filter { $0.type == .patent && $0.patentType == patentType }.count
                    return count == 0 ? nil : ExistingWorkDistributionDatum(
                        id: "patent-\(patentType.rawValue)", label: patentType.title, count: count
                    )
                }
                let unspecified = works.filter { $0.type == .patent && $0.patentType == nil }.count
                if unspecified > 0 {
                    patentItems.append(ExistingWorkDistributionDatum(
                        id: "patent-unspecified", label: AppLocalization.text("未细分专利"), count: unspecified
                    ))
                }
                return patentItems
            }
            let count = works.filter { $0.type == type }.count
            return count == 0 ? [] : [ExistingWorkDistributionDatum(id: type.rawValue, label: type.title, count: count)]
        }
    }

    static func authorship(for works: [ExistingWork], includeEmpty: Bool = false,
                           english: Bool = AppLocalization.language == .english) -> [ExistingWorkDistributionDatum] {
        var rows = AuthorPosition.allCases.compactMap { position -> ExistingWorkDistributionDatum? in
            let count = works.filter { $0.authorPosition == position }.count
            return count > 0 || includeEmpty ? .init(id: position.rawValue, label: position.title, count: count) : nil
        }
        let unassigned = works.filter { $0.authorPosition == nil }.count
        if unassigned > 0 {
            rows.append(.init(id: "unassigned", label: english ? "Unassigned" : "未填写", count: unassigned))
        }
        return rows
    }
}

enum ExistingWorkAnalyticsLayout {
    static func stackCards(width: CGFloat) -> Bool {
        width < 860
    }
}
