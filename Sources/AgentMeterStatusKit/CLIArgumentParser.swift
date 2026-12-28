import Foundation

public enum CLICommand: Equatable, Sendable {
    case help
    case version
    case status(json: Bool)
    case recommend(json: Bool)
    case workload
    case capabilities(json: Bool)
    case schema(CLISchemaName)
    case refresh(waitSeconds: Int)
    case doctor
    case skill
}

public enum CLIArgumentParser {
    public static func parse(_ arguments: [String]) -> Result<CLICommand, CLIUsageError> {
        guard let first = arguments.first else {
            return .failure(.usage)
        }

        switch first {
        case "-h", "--help":
            return .success(.help)
        case "--version", "-V":
            return .success(.version)
        case "status":
            return parseStatus(Array(arguments.dropFirst()))
        case "recommend":
            switch Array(arguments.dropFirst()) {
            case []:
                return .success(.recommend(json: false))
            case ["--json"]:
                return .success(.recommend(json: true))
            case ["--json", "--request", "-"], ["--request", "-", "--json"]:
                return .success(.workload)
            case ["-h"], ["--help"], ["--json", "-h"], ["--json", "--help"],
                 ["-h", "--json"], ["--help", "--json"]:
                return .success(.help)
            default:
                return .failure(.usage)
            }
        case "capabilities":
            switch Array(arguments.dropFirst()) {
            case []:
                return .success(.capabilities(json: false))
            case ["--json"]:
                return .success(.capabilities(json: true))
            default:
                return .failure(.usage)
            }
        case "schema":
            guard arguments.count == 2, let name = CLISchemaName(rawValue: arguments[1]) else {
                return .failure(.usage)
            }
            return .success(.schema(name))
        case "refresh":
            return parseRefresh(Array(arguments.dropFirst()))
        case "doctor":
            if arguments.count > 1 {
                return .failure(.usage)
            }
            return .success(.doctor)
        case "skill":
            if arguments.count > 1 {
                return .failure(.usage)
            }
            return .success(.skill)
        default:
            return .failure(.usage)
        }
    }

    private static func parseStatus(_ arguments: [String]) -> Result<CLICommand, CLIUsageError> {
        var json = false
        for argument in arguments {
            switch argument {
            case "--json":
                json = true
            default:
                return .failure(.usage)
            }
        }
        return .success(.status(json: json))
    }

    private static func parseRefresh(_ arguments: [String]) -> Result<CLICommand, CLIUsageError> {
        var waitSeconds = 0
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--wait" {
                guard index + 1 < arguments.count,
                      let seconds = Int(arguments[index + 1]),
                      seconds >= 0 else {
                    return .failure(.usage)
                }
                waitSeconds = seconds
                index += 2
                continue
            }
            return .failure(.usage)
        }
        return .success(.refresh(waitSeconds: waitSeconds))
    }
}

public enum CLIUsageError: Error, Equatable {
    case usage
}

public enum CLIHelp {
    package static let capabilitiesUsage = "agentmeter capabilities [--json]"
    package static let schemaUsage = "agentmeter schema <name>"
    package static let schemaNames = CLISchemaName.allCases.map(\.rawValue).joined(separator: ", ")

    public static let text = """
    agentmeter — discover CLI support and read AgentMeter usage snapshots

    Usage:
      \(capabilitiesUsage)
      \(schemaUsage)
      agentmeter status [--json]
      agentmeter recommend [--json]
      agentmeter recommend --json --request - < workload.json
      agentmeter recommend --help
      agentmeter refresh [--wait SECONDS]
      agentmeter doctor
      agentmeter skill
      agentmeter --version
      agentmeter --help

    Commands:
      capabilities  Describe supported commands, schemas, and workload limits offline
      schema        Print an embedded JSON Schema by name
                    Names: \(schemaNames)
      status        Print the usage snapshot (table by default, --json for raw JSON)
      recommend     Rank included quota pools from the saved snapshot (table or --json)
                    Use --json --request - to plan jobs from stdin. Suggestions only.
                    Set defaults in Settings → General → Planning preferences.
      refresh       Ask the running app to refresh (agentmeter://refresh)
      doctor        Print a redacted environment and snapshot report
      skill         Print the agent skill markdown (e.g. agentmeter skill > ~/.codex/skills/agentmeter/SKILL.md)

    Exit codes:
      0  success (including a recommendation to defer)
      1  usage error or invalid workload request
      2  snapshot missing or data unavailable (agent access is in Settings → General)
      3  AgentMeter app is not running
      4  refresh timed out waiting for an updated snapshot
      5  unsupported snapshot or workload request version (recommend)

    recommend reads only the saved snapshot and never refreshes it. With --json,
    decisions go to stdout and structured errors go to stderr.
    Start with agentmeter capabilities --json to check what this CLI supports.
    Run agentmeter skill for a complete request and coordinator instructions.
    See agentmeter-coordinator --help in the same Helpers directory for T3 previews.
    """
}
