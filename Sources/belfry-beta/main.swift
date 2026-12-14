// main.swift

import BelfryCLIKit
#if os(macOS)
import BelfryRemoteCLI
#endif
import BelfryShell

#if os(macOS)
await BelfryCLI.main(variant: .beta, launchd: Launchctl(), services: LaunchAgentServiceManager(),
                     tailscale: { TailscaleSnapshot(status: TailscaleCLI.statusJSON(), serve: TailscaleCLI.serveStatusJSON()) },
                     remote: RemoteRunner())
#else
await BelfryCLI.main(variant: .beta, launchd: SystemctlControl(), services: SystemdServiceManager(),
                     tailscale: { TailscaleSnapshot(status: TailscaleCLI.statusJSON(), serve: TailscaleCLI.serveStatusJSON()) })
#endif
