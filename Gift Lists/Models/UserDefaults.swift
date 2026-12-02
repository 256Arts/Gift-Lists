import Foundation

extension UserDefaults {
    
    enum Key {
        static let giftsCreatedCount = "giftsCreatedCount"
        
        static let requireAuthenication = "requireAuthenication"
        static let recipientSummaryInfo = "recipientSummaryInfo"
        static let showEventWallpaper = "showEventWallpaper"
        static let showHolidayCountdown = "showHolidayCountdown"
        static let recipientSortBy = "recipientSortBy"
        static let giftSortBy = "giftSortBy"
        static let hiddenGiftStatuses = "hiddenGiftStatuses"
        static let lastCloudSync = "lastCloudSync"
        /// Whether people sharing a wishlist see how far along my claimed gifts are. Mirrored from
        /// iCloud key-value storage by `SharingPreferences`.
        static let shareGiftProgress = "shareGiftProgress"
        /// The name to put on my Claims when a wishlister's share doesn't carry one.
        static let sharingDisplayName = "sharingDisplayName"
    }
    
}
