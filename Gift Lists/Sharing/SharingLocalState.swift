import CloudKit
import Foundation

/// Everything the sharing engine remembers on this device and this device only.
///
/// Never mirrored: two devices sharing change tags would overwrite each other's, and the published
/// snapshot is what *this* device last sent. Lives as a file in the app's own container, and is
/// wiped when the iCloud account signs out or changes.
struct SharingLocalState: Codable {

    var privateEngineState: CKSyncEngine.State.Serialization?
    var sharedEngineState: CKSyncEngine.State.Serialization?
    /// The SwiftData history token the reconciler last read up to.
    var historyToken: Data?

    // MARK: Wishlister

    /// What was last published for each wishlist gift that has an item zone.
    var items: [UUID: PublishedItem] = [:]
    /// The list share, while the whole wishlist is shared.
    var list: PublishedList?
    /// The list's members as last seen, kept after the list stops being shared: their removal from
    /// item shares that follows keeps their Claims.
    var lastListParticipants: [ParticipantSnapshot] = []
    /// Item zones another of my devices took down, not to be recreated until the gift's deletion
    /// arrives through SwiftData — or a day passes and the gift is plainly still on the wishlist.
    var tombstones: [UUID: Date] = [:]
    /// Owned item zones matching no gift, and when each was first seen orphaned.
    var orphansFirstSeen: [UUID: Date] = [:]
    /// Removed participants who could rejoin with a link, until the wishlister resets or dismisses.
    var resetSuggestions: [ResetSuggestion] = []

    // MARK: Gifter

    /// My Claim per shared gift (`sourceIdentifier`), as last published.
    var claims: [UUID: PublishedClaim] = [:]
    /// Item zones I've joined, keyed by `JoinedItem.key`.
    var joinedItems: [String: JoinedItem] = [:]
    /// Lists I've joined, keyed by owner record name.
    var joinedLists: [String: JoinedList] = [:]
    /// Owners whose list zone just went away, so their items going with it read as `.listUnshared`.
    var lostLists: [String: Date] = [:]
    /// Display names of wishlisters, keyed by owner record name.
    var ownerNames: [String: String] = [:]
    /// My own name as each wishlister's share knows me, shown on my Claims.
    var myNames: [String: String] = [:]

    struct PublishedItem: Codable {
        var fieldHash: String?
        var recordSystemFields: Data?
        var shareURL: URL?
        /// The whole share, archived, so participants can be diffed and edited offline.
        var shareArchive: Data?
        var participants: [ParticipantSnapshot] = []
    }

    struct PublishedList: Codable {
        var shareURL: URL?
        var shareArchive: Data?
        var recordSystemFields: Data?
        var participants: [ParticipantSnapshot] = []
        var isLinkBased = false
    }

    struct ResetSuggestion: Codable, Hashable, Identifiable {
        /// Nil for the list share.
        var gift: UUID?
        var participantName: String
        var id: String { "\(gift?.uuidString ?? "list")/\(participantName)" }
    }

    struct PublishedClaim: Codable {
        var fieldHash: String?
        var recordSystemFields: Data?
        var owner: String
    }

    struct JoinedItem: Codable {
        var owner: String
        var gift: UUID
        var shareURL: URL?
        var key: String { Self.key(owner: owner, gift: gift) }
        static func key(owner: String, gift: UUID) -> String { "\(owner)/\(gift.uuidString)" }
    }

    struct JoinedList: Codable {
        var owner: String
        var shareURL: URL?
        var itemShareURLs: [URL] = []
    }

}

// MARK: - Persistence

extension SharingLocalState {

    private static var fileURL: URL {
        URL.applicationSupportDirectory.appending(path: "Sharing/state.json")
    }

    static func load() -> SharingLocalState {
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(SharingLocalState.self, from: data) else {
            return SharingLocalState()
        }
        return state
    }

    func save() {
        do {
            let url = Self.fileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            print("Sharing: couldn't save local state: \(error.localizedDescription)")
        }
    }

}

// MARK: - Archiving CloudKit records

extension CKRecord {

    var archivedSystemFields: Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    /// A record carrying only the system fields (change tag included) archived earlier.
    static func unarchivingSystemFields(_ data: Data?) -> CKRecord? {
        guard let data, let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

}

extension CKShare {

    var archived: Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: self, requiringSecureCoding: true)
    }

    static func unarchived(_ data: Data?) -> CKShare? {
        guard let data else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKShare.self, from: data)
    }

    /// Accepted participants other than the owner.
    var acceptedParticipantSnapshots: [ParticipantSnapshot] {
        participants.compactMap { participant in
            guard participant.role != .owner,
                  participant.acceptanceStatus == .accepted,
                  let name = participant.userIdentity.userRecordID?.recordName else { return nil }
            return ParticipantSnapshot(
                userRecordName: name,
                name: participant.userIdentity.nameComponents.map { $0.formatted(.name(style: .short)) }
            )
        }
    }

    var isLinkBased: Bool { publicPermission != .none }

}
