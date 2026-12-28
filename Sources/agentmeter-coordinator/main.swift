import AgentMeterCoordinatorKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "mcp" { signal(SIGPIPE, SIG_IGN) }
let result = CoordinatorCommand.run(arguments: arguments, input: .standardInput)
if let output = result.stdout { print(output) }
if let error = result.stderr { fputs(error + "\n", stderr) }
exit(result.exitCode)
