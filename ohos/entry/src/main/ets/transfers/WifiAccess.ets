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
    if (caps.bearerTypes.length !== 1 || caps.bearerTypes[0] !== connection.NetBearType.BEARER_WIFI) return false
    if (caps.networkCap !== undefined) return caps.networkCap.includes(connection.NetCap.NET_CAPABILITY_NOT_METERED)
    // networkCap is optional. The separate cost API describes only the
    // default route, so make sure that it still names the same Wi-Fi.
    return connection.getDefaultNetSync().netId === net.netId && connection.isDefaultNetMeteredSync() === false &&
      connection.getDefaultNetSync().netId === net.netId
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

  // Cheap admission check for an already pinned pool. The periodic check
  // additionally validates capabilities, metering and VPN state.
  static bound(): boolean {
    try {
      return WifiAccess.refs > 0 && connection.getAppNetSync().netId === WifiAccess.netId &&
        connection.getDefaultNetSync().netId === WifiAccess.netId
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
        if (WifiAccess.previous) {
          await WifiAccess.unbind()
          if (WifiAccess.previous) return
        }
        const net = connection.getDefaultNetSync()
        if (!WifiAccess.usable(net) || WifiAccess.hasTunnel()) return
        const prior = connection.getAppNetSync()
        if (prior.netId && prior.netId !== net.netId) return
        WifiAccess.netId = net.netId
        if (!prior.netId) {
          WifiAccess.previous = prior
          try { await connection.setAppNet(net) } catch {
            await WifiAccess.unbind()
            return
          }
        }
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
    if (!prior) {
      WifiAccess.netId = 0
      return
    }
    // A transient platform error must not turn our own binding into an
    // apparently external one. Never undo a route another component chose.
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        if (connection.getAppNetSync().netId === WifiAccess.netId) await connection.setAppNet(prior)
        if (connection.getAppNetSync().netId === WifiAccess.netId) continue
        WifiAccess.previous = undefined
        WifiAccess.netId = 0
        return
      } catch {}
    }
  }

  static async recover(): Promise<void> {
    if (WifiAccess.refs || !WifiAccess.previous) return
    await WifiAccess.serial(async () => {
      if (!WifiAccess.refs && WifiAccess.previous) await WifiAccess.unbind()
    })
  }

  static async release(): Promise<void> {
    await WifiAccess.serial(async () => {
      if (WifiAccess.refs > 1) WifiAccess.refs--
      else await WifiAccess.unbind()
    })
  }
}
