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

  private static issue(net: connection.NetHandle): string {
    if (!net?.netId) return 'wifi-default'
    const caps = connection.getNetCapabilitiesSync(net)
    if (caps.bearerTypes.length !== 1 || caps.bearerTypes[0] !== connection.NetBearType.BEARER_WIFI) return 'wifi-type'
    if (caps.networkCap?.includes(connection.NetCap.NET_CAPABILITY_NOT_METERED)) return ''
    // The optional list can contain only reachability flags. A missing
    // NOT_METERED flag is inconclusive. Query cost for this same default
    // Wi-Fi handle, failing closed if the query fails or the route changes.
    if (connection.getDefaultNetSync().netId !== net.netId) return 'wifi-default'
    try {
      const metered = connection.isDefaultNetMeteredSync()
      if (metered !== false) return metered === true ? 'wifi-metered' : 'wifi-cost'
    } catch { return 'wifi-cost' }
    return connection.getDefaultNetSync().netId === net.netId ? '' : 'wifi-default'
  }

  private static hasTunnel(): boolean {
    return connection.getAllNetsSync().some((net: connection.NetHandle) =>
      connection.getNetCapabilitiesSync(net).bearerTypes.includes(connection.NetBearType.BEARER_VPN))
  }

  // Scheduling must never pin a network or treat a user preference as a route.
  static status(): string {
    let stage = 'wifi-default'
    try {
      const net = connection.getDefaultNetSync()
      stage = 'wifi-capabilities'
      const issue = WifiAccess.issue(net)
      if (issue) return issue
      stage = 'wifi-app'
      const app = connection.getAppNetSync()
      if (app.netId && app.netId !== net.netId) return 'wifi-occupied'
      stage = 'wifi-check'
      return WifiAccess.hasTunnel() ? 'wifi-vpn' : ''
    } catch { return stage }
  }

  static unmetered(): boolean {
    return !WifiAccess.status()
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
      return !!WifiAccess.refs && net.netId === WifiAccess.netId && !WifiAccess.issue(net) &&
        connection.getDefaultNetSync().netId === WifiAccess.netId && !WifiAccess.hasTunnel()
    } catch { return false }
  }

  static async acquire(report?: (reason: string) => void): Promise<boolean> {
    let granted = false
    let stage = 'wifi-confirm'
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
          stage = 'wifi-release'
          await WifiAccess.unbind()
          if (WifiAccess.previous) return
        }
        stage = 'wifi-default'
        const net = connection.getDefaultNetSync()
        stage = 'wifi-capabilities'
        const issue = WifiAccess.issue(net)
        if (issue) { stage = issue; return }
        stage = 'wifi-check'
        if (WifiAccess.hasTunnel()) { stage = 'wifi-vpn'; return }
        stage = 'wifi-app'
        const prior = connection.getAppNetSync()
        if (prior.netId && prior.netId !== net.netId) { stage = 'wifi-occupied'; return }
        WifiAccess.netId = net.netId
        if (!prior.netId) {
          stage = 'wifi-bind'
          WifiAccess.previous = prior
          try { await connection.setAppNet(net) } catch {
            await WifiAccess.unbind()
            return
          }
        }
        stage = 'wifi-confirm'
        WifiAccess.refs = 1
        granted = WifiAccess.valid()
        if (!granted) await WifiAccess.unbind()
      })
    } catch { granted = false }
    if (!granted) report?.(stage)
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
