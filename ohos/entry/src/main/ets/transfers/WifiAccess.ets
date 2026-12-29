import { connection } from '@kit.NetworkKit'

// Scope the binding to our process and to the lifetime of strict Wi-Fi transfers.
// A pre-existing network selection is never changed. In the presence of a VPN
// leave route selection to the system download service instead.
export class WifiAccess {
  private static refs: number = 0
  private static netId: number = 0
  private static previous?: connection.NetHandle
  private static tail: Promise<void> = Promise.resolve()

  private static async serial(operation: () => Promise<void>): Promise<void> {
    const next = WifiAccess.tail.then(operation)
    WifiAccess.tail = next.catch(() => {})
    await next
  }

  private static usable(net: connection.NetHandle): boolean {
    if (!net.netId) return false
    const caps = connection.getNetCapabilitiesSync(net)
    return caps.bearerTypes.length === 1 && caps.bearerTypes[0] === connection.NetBearType.BEARER_WIFI &&
      !!caps.networkCap?.includes(connection.NetCap.NET_CAPABILITY_NOT_METERED)
  }

  private static hasTunnel(): boolean {
    return connection.getAllNetsSync().some((net: connection.NetHandle) =>
      connection.getNetCapabilitiesSync(net).bearerTypes.includes(connection.NetBearType.BEARER_VPN))
  }

  // Scheduling must never pin a network or treat a user preference as a route.
  static unmetered(): boolean {
    try {
      const net = connection.getDefaultNetSync()
      const app = connection.getAppNetSync()
      return (!app.netId || app.netId === net.netId) && WifiAccess.usable(net) && !WifiAccess.hasTunnel()
    } catch { return false }
  }

  static valid(): boolean {
    try {
      const net = connection.getAppNetSync()
      return !!WifiAccess.refs && net.netId === WifiAccess.netId && WifiAccess.usable(net) &&
        connection.getDefaultNetSync().netId === WifiAccess.netId && !WifiAccess.hasTunnel()
    } catch { return false }
  }

  static async acquire(): Promise<boolean> {
    let granted = false
    try {
      await WifiAccess.serial(async () => {
        if (WifiAccess.refs > 0) {
          if (WifiAccess.valid()) {
            WifiAccess.refs++
            granted = true
          }
          return
        }
        const net = connection.getDefaultNetSync()
        if (!WifiAccess.usable(net) || WifiAccess.hasTunnel()) return
        const prior = connection.getAppNetSync()
        if (prior.netId && prior.netId !== net.netId) return
        if (!prior.netId) {
          await connection.setAppNet(net)
          WifiAccess.previous = prior
        }
        WifiAccess.netId = net.netId
        WifiAccess.refs = 1
        granted = WifiAccess.valid()
        if (!granted) await WifiAccess.unbind()
      })
    } catch { return false }
    return granted
  }

  private static async unbind(): Promise<void> {
    WifiAccess.refs = 0
    const prior = WifiAccess.previous
    if (prior && connection.getAppNetSync().netId === WifiAccess.netId) {
      await connection.setAppNet(prior)
    }
    WifiAccess.previous = undefined
    WifiAccess.netId = 0
  }

  static async release(): Promise<void> {
    await WifiAccess.serial(async () => {
      if (WifiAccess.refs > 1) WifiAccess.refs--
      else await WifiAccess.unbind()
    })
  }
}
