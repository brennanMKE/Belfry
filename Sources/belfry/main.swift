// main.swift

import BelfryCLIKit
import Foundation

let result = await BelfryCLI.run(Array(CommandLine.arguments.dropFirst()), context: .live())
FileHandle.standardOutput.write(Data(result.stdout.utf8))
FileHandle.standardError.write(Data(result.stderr.utf8))
exit(result.exitCode.rawValue)
