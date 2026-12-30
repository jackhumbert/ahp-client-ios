import AgentHostProtocol
import Testing
@testable import AHPApp

/// The session list's filter: a machine, an agent, or both.
@MainActor
struct SessionFilterTests {
    let studio = Machine(
        id: "studio", label: "Studio", folder: "ahp-file:///studio/", connected: true, agents: ["claude", "goose"])
    let mini = Machine(
        id: "mini", label: "Mini", folder: "ahp-file:///mini/", connected: true, agents: ["claude"])
    let laptop = Machine(
        id: "laptop", label: "Laptop", folder: "ahp-file:///laptop/", connected: false, agents: [])
    var machines: [Machine] { [studio, mini, laptop] }

    private func session(_ provider: String, in folder: String?) -> SessionSummary {
        SessionSummary(
            provider: provider,
            title: "",
            status: .idle,
            workingDirectories: folder.map { [$0] },
            resource: "\(provider):/1",
            createdAt: "2026-01-01T00:00:00.000Z",
            modifiedAt: "2026-01-01T00:00:00.000Z"
        )
    }

    private func agent(_ provider: String) -> AgentInfo {
        AgentInfo(provider: provider, displayName: provider, description: "", models: [])
    }

    @Test func anEmptyFilterMatchesEverything() {
        let filter = SessionFilter()
        #expect(!filter.isActive)
        #expect(filter.matches(session("claude", in: nil), machines: machines))
        #expect(filter.matches(session("goose", in: "ahp-file:///studio/repo"), machines: []))
    }

    @Test func aMachineMatchesOnlySessionsInItsFolders() {
        let filter = SessionFilter(machineID: "studio")
        #expect(filter.isActive)
        #expect(filter.matches(session("claude", in: "ahp-file:///studio/repo"), machines: machines))
        #expect(!filter.matches(session("claude", in: "ahp-file:///mini/repo"), machines: machines))
        #expect(!filter.matches(session("claude", in: nil), machines: machines))
    }

    @Test func machineAndAgentCombine() {
        let filter = SessionFilter(machineID: "studio", provider: "goose")
        #expect(filter.matches(session("goose", in: "ahp-file:///studio/repo"), machines: machines))
        #expect(!filter.matches(session("claude", in: "ahp-file:///studio/repo"), machines: machines))
        #expect(!filter.matches(session("goose", in: "ahp-file:///mini/repo"), machines: machines))
    }

    @Test func choosingAMachineDropsAnAgentItDoesNotRun() {
        var filter = SessionFilter(provider: "goose")
        filter.select(machine: studio)
        #expect(filter == SessionFilter(machineID: "studio", provider: "goose"))
        filter.select(machine: mini)
        #expect(filter == SessionFilter(machineID: "mini"))
    }

    /// An offline machine lists no agents, which does not mean it has none.
    @Test func anOfflineMachineKeepsTheAgent() {
        var filter = SessionFilter(provider: "goose")
        filter.select(machine: laptop)
        #expect(filter == SessionFilter(machineID: "laptop", provider: "goose"))
        filter.select(machine: nil)
        #expect(filter == SessionFilter(provider: "goose"))
    }

    @Test func onlyTheChosenMachinesAgentsAreOffered() {
        let agents = [agent("claude"), agent("goose")]
        func offered(_ filter: SessionFilter) -> [String] {
            filter.agents(from: agents, machines: machines).map(\.provider)
        }
        #expect(offered(SessionFilter()) == ["claude", "goose"])
        #expect(offered(SessionFilter(machineID: "mini")) == ["claude"])
        #expect(offered(SessionFilter(machineID: "laptop")) == ["claude", "goose"])
    }
}
