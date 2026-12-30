import AgentHostProtocol
import Foundation

/// What the session list is narrowed to, from its filter menu. The parts
/// combine: a machine and an agent together show that agent's sessions there.
struct SessionFilter: Equatable {
    /// A machine behind a gateway (`Machine.id`); nil shows every machine.
    var machineID: String?
    /// An agent's provider id; nil shows every agent.
    var provider: String?
    /// Lists the archived sessions in place of the others. Which those are
    /// depends on their parents too: ``AppStore/sessions(_:archived:)``.
    var archived = false

    var isActive: Bool { machineID != nil || provider != nil || archived }

    /// Whether the machine and agent let `summary` through.
    func matches(_ summary: SessionSummary, machines: [Machine]) -> Bool {
        if let provider, summary.provider != provider { return false }
        if let machineID, Machine.of(summary.workingDirectory, in: machines)?.id != machineID { return false }
        return true
    }

    /// Narrows to `machine` (nil for all), dropping an agent it does not run:
    /// that pair could only ever show an empty list. An offline machine lists
    /// no agents, so nothing is known to be missing and the agent stays.
    mutating func select(machine: Machine?) {
        machineID = machine?.id
        if let machine, let provider, !machine.agents.isEmpty, !machine.agents.contains(provider) {
            self.provider = nil
        }
    }

    /// The agents worth offering: those the chosen machine runs, else all.
    func agents(from agents: [AgentInfo], machines: [Machine]) -> [AgentInfo] {
        guard let machine = machines.first(where: { $0.id == machineID }), !machine.agents.isEmpty else {
            return agents
        }
        return agents.filter { machine.agents.contains($0.provider) }
    }
}
