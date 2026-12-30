import AgentHostProtocol
import SwiftUI

extension View {
    /// Asks for `session`'s new title while `isPresented`.
    func renameSession(_ session: SessionSummary?, isPresented: Binding<Bool>) -> some View {
        modifier(RenameSessionAlert(session: session, isPresented: isPresented))
    }

    /// Asks before archiving `session` while its agent works: a host may stop
    /// the agent then (ahp-py's Claude host does).
    func confirmArchiving(
        isPresented: Binding<Bool>, archive: @escaping () -> Void
    ) -> some View {
        alert("Archive while the agent is working?", isPresented: isPresented) {
            Button("Archive", role: .destructive, action: archive)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can stop what it is doing.")
        }
    }
}

private struct RenameSessionAlert: ViewModifier {
    @Environment(AppStore.self) private var store
    let session: SessionSummary?
    @Binding var isPresented: Bool
    @State private var title = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) {
                if isPresented { title = session?.title ?? "" }
            }
            .alert("Rename Session", isPresented: $isPresented) {
                TextField("Title", text: $title)
                    .textInputAutocapitalization(.sentences)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    guard let uri = session?.resource else { return }
                    Task { await store.renameSession(uri: uri, to: title) }
                }
            }
    }
}
