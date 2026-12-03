import Foundation
@testable import HeydayWidgetKit
import Testing

@Suite("WidgetSnapshotTests")
struct WidgetSnapshotTests {
    @Test func snapshotStoreSavesLoadsAndClearsAtomically() {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "heyday-widget-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appending(path: HeydayWidgetConstants.snapshotFilename)
        let store = WidgetSnapshotStore(fileURL: fileURL)

        #expect(store.load() == .empty)

        let now = Date(timeIntervalSince1970: 1_764_500_000)
        let snapshot = WidgetSnapshot.sample(referenceDate: now)
        #expect(store.save(snapshot) == true)

        let loaded = store.load()
        #expect(loaded == snapshot)
        #expect(loaded.unreadItems.count == 3)
        #expect(loaded.privateArrivalDates.count == snapshot.items.count)

        store.clear()
        #expect(store.load() == .empty)
    }

    @Test func deepLinksRoundTripBoxesAndConversationsWithSpecialCharacters() {
        let cases: [WidgetDeepLink] = [
            .mebox,
            .screener,
            .replyLater,
            .setAside,
            .conversation(accountID: "alice@proton.me@mail.proton.me:443", conversationID: "proton:conv+123/abc="),
        ]

        for link in cases {
            let url = link.url
            #expect(url.scheme == HeydayWidgetConstants.urlScheme)
            #expect(WidgetDeepLink(url: url) == link)
        }

        #expect(WidgetDeepLink(url: URL(string: "https://example.com/mebox")!) == nil)
        #expect(WidgetDeepLink(url: URL(string: "heyday://conversation?account=only")!) == nil)
        #expect(WidgetDeepLink(url: URL(string: "heyday://unknown")!) == nil)
    }

    @Test func mailItemFormattingAndInitialsHandleEdgeCases() {
        let named = WidgetMailItem(
            accountID: "acc",
            accountEmail: "me@proton.me",
            conversationID: "c1",
            senderName: "Mina Park",
            senderAddress: "mina@studio.kr",
            subject: "",
            preview: "",
            date: nil,
            isSeen: false
        )
        #expect(named.displaySender == "Mina Park")
        #expect(named.senderInitials == "MP")
        #expect(named.displaySubject == "(No Subject)")
        #expect((0..<8).contains(named.avatarColorIndex))

        let nameless = WidgetMailItem(
            accountID: "acc",
            accountEmail: "me@proton.me",
            conversationID: "c2",
            senderName: "   ",
            senderAddress: "alerts@bank.co.kr",
            subject: "Receipt",
            preview: "Paid",
            date: nil,
            isSeen: true
        )
        #expect(nameless.displaySender == "alerts@bank.co.kr")
        #expect(nameless.senderInitials == "AB")
        #expect(nameless.displaySubject == "Receipt")
    }
}
