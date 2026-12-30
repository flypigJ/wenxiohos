import { accountCookie, AccountStore, CopyBinding } from './AccountStore'
import { browserCookie, checkFor } from './AccountCookies'
import { cookieSignal } from './drives/Session'
import { Presence } from './AccountGroups'
import { Login } from './drives/Protocol'
import { Personal } from './Personal'
import { DriveFile } from './Files'

const REJECTION_LIMIT = 3

function identityConflict(error: Error): boolean {
  return ['登录信息不匹配', '本机账号身份冲突', '网盘账号已变更', '阿里云盘账号已变更，请重新登录'].includes(error.message)
}

// A rejected session is remembered only for this open page. Do not cache
// the page's login object, write credentials or pass them to a UI callback.
function sameCandidate(login: Login): (candidate: Login) => boolean {
  const access = login.access
  const subject = login.subject
  const device = login.device
  const client = login.client
  const proof = login.verification
  return (candidate: Login): boolean => candidate.access === access && candidate.subject === subject &&
    candidate.device === device && candidate.client === client && candidate.verification === proof
}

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
  private rejected?: (candidate: Login) => boolean
  private denials: number = 0
  private retryAvailable: boolean = false
  private retryReason: string = ''
  private onRetry?: (available: boolean, reason?: string) => void
  private checkNow?: () => void

  static expired(err: Error): boolean {
    return /登录已过期|登录已失效|请重新登录网盘|请在官网重新登录|身份验证已过期|登录会话已过期/.test(err.message || '')
  }

  static legacyPage(platform: string): boolean {
    return !checkFor(platform) && AccountStore.knownWeb(platform)
  }

  static async open(platform: string, binding?: CopyBinding): Promise<Personal | undefined> {
    const check = checkFor(platform)
    if (check) {
      const current = await accountCookie(check.origin, undefined, binding)
      return current ? new Personal(platform, undefined, current, binding) : undefined
    }
    const login = binding === undefined ? AccountStore.active(platform) : AccountStore.copyLogin(binding, platform)
    return login ? new Personal(platform, login, undefined, binding) : undefined
  }

  // Do not navigate a browser or list files for the account switcher. For
  // Lanzou inspect only the dashboard identity. Quota errors do not expire a login.
  static async presence(platform: string, last: Presence,
    onCapacity?: (id: string, used: number, total: number) => void, force: boolean = false,
    onFailure?: () => void): Promise<Presence | undefined> {
    const current = AccountStore.watching(platform)
    if (AccountStore.expired(platform)) return Presence.Check
    const check = checkFor(platform)
    const legacy = AccountStore.legacy(platform)
    // A failed quota call must neither extend a previous success nor sign it out.
    const unchanged = last === Presence.Active ? undefined : Presence.Check
    let account: Personal | undefined
    let expired = false
    let failed = false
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
        expired = DriveLogin.expired(error as Error)
        failed = !expired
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
      if (failed) {
        onFailure?.()
        return unchanged
      }
      if (account.total > 0) onCapacity?.(platform, account.used, account.total)
      return check || account.total > 0 ? Presence.Active : unchanged
    } catch {
      if (!current()) return undefined
      if (!expired) onFailure?.()
      return expired ? Presence.Check : unchanged
    } finally { account?.close() }
  }

  start(platform: string, success: (account: Personal, files: DriveFile[]) => void,
    readLogin?: () => Promise<Login | undefined>, isolated: boolean = false,
    onRetry?: (available: boolean, reason?: string) => void): void {
    if (this.stopped || this.timer !== -1 || (!checkFor(platform) && !readLogin)) return
    this.readLogin = readLogin
    this.isolated = isolated
    this.onRetry = onRetry
    if (isolated) this.watching = AccountStore.watchingLogin(platform)
    this.checkNow = (): void => { this.check(platform, success) }
    this.timer = setInterval(this.checkNow, 1600)
    this.checkNow()
  }

  private showRetry(available: boolean, reason?: string): void {
    if (this.retryAvailable === available && (!reason || reason === this.retryReason)) return
    this.retryAvailable = available
    this.retryReason = reason ?? ''
    try { this.onRetry?.(available, reason) } catch {}
  }

  private clearDenials(): void {
    this.rejected = undefined
    this.denials = 0
    this.nextCheck = 0
    this.showRetry(false)
  }

  retry(): void {
    if (this.stopped || this.running || !this.retryAvailable) return
    this.clearDenials()
    this.checkNow?.()
  }

  private async check(platform: string, success: (account: Personal, files: DriveFile[]) => void): Promise<void> {
    if (this.running || this.stopped || (!this.rejected && Date.now() < this.nextCheck)) return
    if (this.watching && !this.watching()) { this.stop(); return }
    this.running = true
    let attempted: Login | undefined
    let profileUnavailable = false
    try {
      let login: Login | undefined
      let pinned: string | undefined
      if (this.readLogin) {
        login = await this.readLogin()
        if (!login?.access || this.stopped || login.platform !== platform) return
      } else {
        pinned = await browserCookie(platform, this.isolated)
        if (!pinned || this.stopped) return
      }
      if (this.watching && !this.watching()) { this.stop(); return }
      const auth: Login = login ?? { platform, access: pinned ?? '', subject: '', device: '', client: '', cookie: true }
      // Keep observing the page while blocked, but never create an account
      // candidate or contact the provider again for the same rejected login.
      if (this.rejected && !this.rejected(auth)) this.clearDenials()
      if (this.stopped || this.denials >= REJECTION_LIMIT || Date.now() < this.nextCheck) return
      if (login && !this.isolated) AccountStore.bindWeb(login)
      if (this.isolated) this.candidate = AccountStore.begin(auth)
      attempted = auth
      const account = new Personal(platform, login, pinned)
      this.pending = account
      // Baidu authenticates without quota. Validate only the first page
      // where supported, leaving full pagination to the native directory.
      if (platform !== 'baidu') await account.connect()
      if (this.stopped) return
      const files = await account.list('0', account.loginPageSize > 0)
      if (this.stopped || this.pending !== account) return
      // The account seen by the provider must belong to the very same
      // credentials as the root listing. Recheck the page after both calls.
      let subject = ''
      if (this.isolated) {
        try { subject = await account.identify() } catch (error) {
          // A new login can get an isolated local owner without proof.
          // A targeted re-login must wait for the same verified identity.
          if (DriveLogin.expired(error as Error)) throw new Error('登录已过期')
          if (identityConflict(error as Error)) throw new Error((error as Error).message)
          profileUnavailable = true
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
    } catch (error) {
      this.pending?.close()
      this.pending = undefined
      if (this.stopped) return
      if (this.watching && !this.watching()) { this.stop(); return }
      const rejected = attempted && !profileUnavailable &&
        (DriveLogin.expired(error as Error) || identityConflict(error as Error))
      const message = (error as Error)?.message ?? ''
      if (attempted && message === '登录账号不符，请使用所选账号重新登录') {
        this.rejected = sameCandidate(attempted)
        this.denials = REJECTION_LIMIT
        this.showRetry(true, message)
      } else if (attempted && rejected) {
        this.rejected = sameCandidate(attempted)
        this.denials++
        this.showRetry(this.denials >= REJECTION_LIMIT)
      } else if (attempted) {
        // A timeout permits a manual retry without counting as a login
        // rejection or suspending automatic checks.
        this.rejected = undefined
        this.denials = 0
        if (message === '暂时无法核验所选账号，请稍后重试') this.showRetry(true, message)
        else this.showRetry(/超时|连接网盘失败|网络异常|timed?\s*out/i.test(message))
      }
      this.nextCheck = Date.now() + 8000
    } finally {
      if (this.candidate >= 0) AccountStore.end(this.candidate)
      this.candidate = -1
      this.running = false
    }
  }

  stop(): void {
    this.stopped = true
    this.clearDenials()
    this.onRetry = undefined
    this.checkNow = undefined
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
