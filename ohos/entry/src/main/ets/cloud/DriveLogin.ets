import { webview } from '@kit.ArkWeb'
import { cookieSignal } from './drives/Session'
import { Presence } from './AccountGroups'
import { Login } from './drives/Protocol'
import { Personal } from './Personal'
import { DriveFile } from './Files'

interface SessionCheck {
  origin: string
  names: string[]
}

function checkFor(platform: string): SessionCheck | undefined {
  switch (platform) {
    case 'quark': return { origin: 'https://drive-pc.quark.cn/1/clouddrive/', names: ['__pus', '__puus'] }
    case 'uc': return { origin: 'https://pc-api.uc.cn/1/clouddrive/', names: ['__pus', '__puus'] }
    case 'pan115': return { origin: 'https://webapi.115.com/', names: ['UID', 'CID', 'SEID'] }
    case 'ctfile': return { origin: 'https://api.ctfile.com/v4/', names: ['ctfile_session'] }
    case 'lanzou': return { origin: 'https://pc.woozooo.com/', names: ['ylogin', 'phpdisk_info'] }
    case 'baidu': return { origin: 'https://pan.baidu.com/api/', names: ['BDUSS'] }
    default: return undefined
  }
}

// A cookie is a signal to check the service, never evidence of a successful login.
export class DriveLogin {
  private timer: number = -1
  private pending?: Personal
  private stopped: boolean = false
  private running: boolean = false
  private nextCheck: number = 0
  private readLogin?: () => Promise<Login | undefined>

  static async ready(platform: string): Promise<boolean> {
    const check = checkFor(platform)
    if (!check) return false
    const raw = await webview.WebCookieManager.fetchCookie(check.origin)
    const parts = raw.split(';').map((s: string) => s.trim())
    return check.names.every((name: string) => parts.some((s: string) => s.startsWith(name + '=') &&
      s.length > name.length + 1))
  }

  // On the drives tab only query account metadata for a present cookie.
  // Never open a browser, enumerate files or try credentials in the background.
  static async presence(platform: string, last: Presence): Promise<Presence | undefined> {
    if (!checkFor(platform)) {
      const signal = await cookieSignal(platform)
      if (signal === undefined) return undefined
      if (!signal) return Presence.Off
      return last === Presence.Active ? undefined : Presence.Check
    }
    if (!await DriveLogin.ready(platform)) return Presence.Off
    if (last === Presence.Active) return undefined
    const account = new Personal(platform)
    try {
      await account.connect()
      return await DriveLogin.ready(platform) ? Presence.Active : Presence.Off
    } catch {
      return Presence.Check
    } finally { account.close() }
  }

  start(platform: string, success: (account: Personal, files: DriveFile[]) => void,
    readLogin?: () => Promise<Login | undefined>): void {
    if (this.stopped || this.timer !== -1 || (!checkFor(platform) && !readLogin)) return
    this.readLogin = readLogin
    this.timer = setInterval(() => { this.check(platform, success) }, 1600)
    this.check(platform, success)
  }

  private async check(platform: string, success: (account: Personal, files: DriveFile[]) => void): Promise<void> {
    if (this.running || this.stopped || Date.now() < this.nextCheck) return
    this.running = true
    try {
      let login: Login | undefined
      if (this.readLogin) {
        login = await this.readLogin()
        if (!login || this.stopped || login.platform !== platform) return
      } else if (!await DriveLogin.ready(platform) || this.stopped) return
      const account = new Personal(platform, login)
      this.pending = account
      await account.connect()
      if (this.stopped) return
      const files = await account.list('0')
      if (this.stopped || this.pending !== account) return
      if (login && this.readLogin) {
        const current = await this.readLogin()
        if (this.stopped) return
        if (current?.access !== login.access || current?.platform !== platform) throw new Error('登录状态已变更')
      }
      this.pending = undefined
      this.stop()
      success(account, files)
    } catch {
      this.pending?.close()
      this.pending = undefined
      this.nextCheck = Date.now() + 8000
    } finally {
      this.running = false
    }
  }

  stop(): void {
    this.stopped = true
    this.readLogin = undefined
    if (this.timer !== -1) clearInterval(this.timer)
    this.timer = -1
    this.pending?.close()
    this.pending = undefined
  }
}
