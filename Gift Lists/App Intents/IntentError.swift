import AppIntents

/// Errors surfaced to Siri / Shortcuts when an intent can't complete.
enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case notFound
    case wishlistGiftHasNoStatus

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notFound:
            "Sorry, I couldn't find that in your gift lists."
        case .wishlistGiftHasNoStatus:
            "Gifts on your own wishlist don't have a status. The people giving them keep track."
        }
    }
}
