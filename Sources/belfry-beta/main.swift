// main.swift

import BelfryCLIKit
import BelfryShell

await BelfryCLI.main(variant: .beta, launchd: Launchctl(), services: LaunchAgentServiceManager(),
                     tailscale: { TailscaleSnapshot(status: TailscaleCLI.statusJSON(), serve: TailscaleCLI.serveStatusJSON()) })
