//// 
// Created for Scrubber on 12/16/26
// 

import Foundation
import SwiftData

/// How the Collection table is set up. The app keeps a single instance, created the first time
/// a preference is changed; until then every column is shown.
@Model
final class CollectionPreferences {
    /// `TrackColumn` raw values the user has turned off. Hidden columns are stored (rather than
    /// visible ones) so that a column added in a later version shows up by default.
    var hiddenColumnNames: [String] = []

    init(hiddenColumnNames: [String] = []) {
        self.hiddenColumnNames = hiddenColumnNames
    }

    /// The columns to show, in table order.
    var visibleColumns: [TrackColumn] {
        TrackColumn.allCases.filter { !hiddenColumnNames.contains($0.rawValue) }
    }

    func isVisible(_ column: TrackColumn) -> Bool {
        !hiddenColumnNames.contains(column.rawValue)
    }

    /// Shows or hides `column`. The last visible column can't be hidden, so the table is never empty.
    func setVisible(_ column: TrackColumn, _ isVisible: Bool) {
        if isVisible {
            hiddenColumnNames.removeAll { $0 == column.rawValue }
        } else if visibleColumns.count > 1, !hiddenColumnNames.contains(column.rawValue) {
            hiddenColumnNames.append(column.rawValue)
        }
    }
}
