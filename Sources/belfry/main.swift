// main.swift

import BelfryCLIKit
import BelfryShell

await BelfryCLI.main(variant: .prod, launchd: Launchctl())
