import HeydayKit
import SwiftUI

/// The middle column while a search is on.
struct SearchResultsList: View {
    let query: String
    let workspace: Workspace

    private var store: Store<SearchFeature> { workspace.search(query) }
    private var searchMailbox: Store<MailboxFeature> {
        workspace.mailbox(workspace.directory.path(for: .all) ?? workspace.directory.inbox)
    }

    private var failedAction: MailError? {
        searchMailbox.state.failedAction ?? workspace.inbox.state.failedAction
    }

    var body: some View {
        Group {
            switch store.state.results {
            case .searching:
                ConversationListPlaceholder()
            case .unavailable(let error):
                ContentUnavailableView {
                    Label("Search Failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.userMessage)
                } actions: {
                    Button("Try Again") { store.send(.opened) }
                }
            case .found(let conversations) where conversations.isEmpty:
                ContentUnavailableView.search(text: query)
            case .found(let conversations):
                ConversationList(sections: [.init(title: nil, conversations: conversations)], workspace: workspace) {}
            }
        }
        .navigationTitle(workspace.isBatchSelecting ? "\(workspace.batchSelectedConversations.count) Selected" : "Search")
        .subtitled(workspace.isBatchSelecting ? "" : "“\(query)”")
        .task(id: query) {
            store.send(.opened)
        }
        .alert(
            "The Mail Server Refused That",
            isPresented: Binding(
                get: { failedAction != nil },
                set: {
                    if !$0 {
                        searchMailbox.send(.failedActionDismissed)
                        workspace.inbox.send(.failedActionDismissed)
                    }
                }
            ),
            presenting: failedAction
        ) { _ in
            Button("OK") {}
        } message: { failure in
            Text(failure.userMessage)
        }
    }
}
