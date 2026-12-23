// main.swift

import BelfryCLIKit
#if os(macOS)
import BelfryRemoteCLI
#endif
import BelfryShell

#if os(macOS)
await BelfryCLI.main(variant: .prod, launchd: Launchctl(), services: LaunchAgentServiceManager(),
                     tailscale: { TailscaleSnapshot(status: TailscaleCLI.statusJSON(), serve: TailscaleCLI.serveStatusJSON()) },
                     remote: RemoteRunner(), exec: { Handoff.exec($0, arguments: $1) })
#else
await BelfryCLI.main(variant: .prod, launchd: SystemctlControl(), services: SystemdServiceManager(),
                     tailscale: { TailscaleSnapshot(status: TailscaleCLI.statusJSON(), serve: TailscaleCLI.serveStatusJSON()) },
                     exec: { Handoff.exec($0, arguments: $1) })
#endif
