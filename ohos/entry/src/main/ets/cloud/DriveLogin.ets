import { accountCookie, AccountStore } from './AccountStore'
import { browserCookie, checkFor } from './AccountCookies'
import { cookieSignal } from './drives/Session'
import { Presence } from './AccountGroups'
import { Login } from './drives/Protocol'
import { Personal } from './Personal'
import { DriveFile } from './Files'

// A cookie is a signal to check the service, never evidence of a successful login.
export class DriveLogin {
  private timer: number = -1
  private pending?: Personal
  private stopped: boolean = false
  private running: boolean = false
  private nextCheck: number = 0
  private readLogin?: () => Promise<Login | undefined>
  private isolated: boolean = false
  private candidate: number = -1
  private watching?: () => boolean

  static expired(err: Error): boolean {
    return /登录已过期|登录已失效|请重新登录网盘|请在官网重新登录|身份验证已过期|登录会话已过期/.test(err.message || '')
  }

  static legacyPage(platform: string): boolean {
    return !checkFor(platform) && AccountStore.knownWeb(platform)
  }

  static async open(platform: string): Promise<Personal | undefined> {
    const check = checkFor(platform)
    if (check) {
      const current = await accountCookie(check.origin)
      return current ? new Personal(platform, undefined, current) : undefined
    }
    const login = AccountStore.active(platform)
    return login ? new Personal(platform, login) : undefined
  }

  // Do not navigate a browser or list files for the account switcher. For
  // Lanzou inspect only the dashboard identity. Quota errors do not expire a login.
  static async presence(platform: string, last: Presence,
    onCapacity?: (id: string, used: number, total: number) => void, force: boolean = false): Promise<Presence | undefined> {
    const current = AccountStore.watching(platform)
    if (AccountStore.expired(platform)) return Presence.Check
    const check = checkFor(platform)
    const legacy = AccountStore.legacy(platform)
    // A failed quota call must neither extend a previous success nor sign it out.
    const unchanged = last === Presence.Active ? undefined : Presence.Check
    let account: Personal | undefined
    let expired = false
    try {
      if (!check && legacy) {
        const signal = await cookieSignal(platform)
        if (signal === undefined || !current()) return undefined
        return signal ? unchanged : Presence.Off
      }
      // A legacy page can switch accounts without writing to the account book.
      // Pin its exact cookie before sending a request and check it on both outcomes.
      const pinned = check && legacy ? await accountCookie(check.origin) : undefined
      if (!current()) return undefined
      if (pinned === '') return Presence.Off
      account = pinned ? new Personal(platform, undefined, pinned) : await DriveLogin.open(platform)
      if (!current()) return undefined
      if (!account) return Presence.Off
      if (last === Presence.Active && !force) return undefined
      try {
        await account.connect(true)
        if (!current()) return undefined
        if (!check) await account.capacity()
      } catch (error) {
        if (!DriveLogin.expired(error as Error)) return current() ? unchanged : undefined
        expired = true
      }
      if (!current()) return undefined
      if (check && pinned && pinned !== await accountCookie(check.origin)) {
        return current() ? Presence.Check : undefined
      }
      if (!current()) return undefined
      if (expired) {
        await AccountStore.expire(platform)
        return AccountStore.expired(platform) ? Presence.Check : undefined
      }
      if (account.total > 0) onCapacity?.(platform, account.used, account.total)
      return check || account.total > 0 ? Presence.Active : unchanged
    } catch {
      if (!current()) return undefined
      return expired ? Presence.Check : unchanged
    } finally { account?.close() }
  }

  start(platform: string, success: (account: Personal, files: DriveFile[]) => void,
    readLogin?: () => Promise<Login | undefined>, isolated: boolean = false): void {
    if (this.stopped || this.timer !== -1 || (!checkFor(platform) && !readLogin)) return
    this.readLogin = readLogin
    this.isolated = isolated
    if (isolated) this.watching = AccountStore.watchingLogin(platform)
    this.timer = setInterval(() => { this.check(platform, success) }, 1600)
    this.check(platform, success)
  }

  private async check(platform: string, success: (account: Personal, files: DriveFile[]) => void): Promise<void> {
    if (this.running || this.stopped || Date.now() < this.nextCheck) return
    if (this.watching && !this.watching()) { this.stop(); return }
    this.running = true
    try {
      let login: Login | undefined
      let pinned: string | undefined
      if (this.readLogin) {
        login = await this.readLogin()
        if (!login || this.stopped || login.platform !== platform) return
        if (!this.isolated) AccountStore.bindWeb(login)
      } else {
        pinned = await browserCookie(platform, this.isolated)
        if (!pinned || this.stopped) return
      }
      if (this.watching && !this.watching()) { this.stop(); return }
      const auth: Login = login ?? { platform, access: pinned ?? '', subject: '', device: '', client: '', cookie: true }
      if (this.isolated) this.candidate = AccountStore.begin(auth)
      const account = new Personal(platform, login, pinned)
      this.pending = account
      // Baidu authenticates against the root listing. Quota is optional
      // and a large root must not keep the browser open until its last page.
      if (platform !== 'baidu') await account.connect()
      if (this.stopped) return
      const files = await account.list('0', platform === 'baidu')
      if (this.stopped || this.pending !== account) return
      // The account seen by the provider must belong to the very same
      // credentials as the root listing. Recheck the page after both calls.
      let subject = ''
      if (this.isolated) {
        try { subject = await account.identify() } catch (error) {
          // A profile outage cannot invalidate a valid directory. Without a
          // confirmed ID this sign-in will get a fresh, isolated local owner.
          if (DriveLogin.expired(error as Error)) throw new Error('登录已过期')
        }
      }
      if (this.stopped || this.pending !== account) return
      if (login && this.readLogin) {
        const current = await this.readLogin()
        if (this.stopped) return
        if (current?.access !== login.access || current?.subject !== login.subject ||
          current?.platform !== platform) throw new Error('登录状态已变更')
      } else if (await browserCookie(platform, this.isolated) !== pinned) {
        throw new Error('登录状态已变更')
      }
      if (this.stopped || this.pending !== account) return
      if (this.isolated) await AccountStore.accept(this.candidate, auth, account.name, subject)
      if (this.stopped || this.pending !== account) return
      this.pending = undefined
      this.stop()
      success(account, files)
    } catch {
      this.pending?.close()
      this.pending = undefined
      this.nextCheck = Date.now() + 8000
    } finally {
      if (this.candidate >= 0) AccountStore.end(this.candidate)
      this.candidate = -1
      this.running = false
    }
  }

  stop(): void {
    this.stopped = true
    if (this.candidate >= 0) AccountStore.end(this.candidate)
    this.candidate = -1
    this.readLogin = undefined
    this.watching = undefined
    if (this.timer !== -1) clearInterval(this.timer)
    this.timer = -1
    this.pending?.close()
    this.pending = undefined
  }
}
