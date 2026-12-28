import AgentMeterCoordinatorKit
import Foundation

let result = CoordinatorCommand.run(arguments: Array(CommandLine.arguments.dropFirst()), input: .standardInput)
if let output = result.stdout { print(output) }
if let error = result.stderr { fputs(error + "\n", stderr) }
exit(result.exitCode)
