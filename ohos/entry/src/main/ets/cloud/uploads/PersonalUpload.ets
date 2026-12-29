// Only a user-initiated system document picker can supply this upload's input.
import { ApplicationStateChangeCallback, common } from '@kit.AbilityKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { accountCookie, AccountStore } from '../AccountStore'
import { checkFor } from '../AccountCookies'
import { UploadFile, UploadProgress, validParent } from './UploadFile'
import { UploadSession } from './UploadSession'
import { uploadBaidu } from './BaiduUpload'
import { QuarkUpload } from './QuarkUpload'

export { UploadProgress }

function uploadError(reason: string, submitted: boolean): string {
  if (reason === 'login') return '登录已过期，请重新登录网盘'
  if (reason === 'duplicate') return '当前目录已有同名文件或文件夹，请重命名后重试'
  if (reason === 'quota') return '网盘剩余空间不足'
  if (reason === 'account') return '登录状态已变更，请重新进入网盘核对'
  if (submitted || reason === 'receipt' || reason === 'pending') return '上传结果未确认，请先刷新网盘目录核对'
  if (reason === 'cancel') return '已取消上传'
  if (reason === 'background') return '应用已切至后台，上传已停止'
  if (reason === 'name') return '文件名无效，请重命名后重试'
  if (reason === 'local') return '请选择本机已保存的普通文件'
  if (reason === 'empty') return '不支持上传空文件'
  if (reason === 'changed') return '本地文件已变化，请重新选择'
  if (reason === 'large' || reason === 'range') return '文件大小或分片超出上传范围'
  if (reason === 'list') return '无法检查目标目录，请刷新后重试'
  if (reason === 'host') return '网盘返回的上传地址无效，已停止上传'
  if (reason === 'reply' || reason === 'refused') return '网盘未接受上传，请检查账号和文件权限'
  if (reason === 'checksum') return '上传分片校验失败，已停止上传'
  if (reason === 'network') return '上传中断，请检查网络后重试'
  return '上传失败，请检查所选文件和网盘状态'
}

function pickedUri(value: string): boolean {
  if (!/^file:\/\/(?:docs|media)\/[^?#\\\x00-\x1f\x7f]+$/.test(value)) return false
  for (const segment of value.slice(value.indexOf('/', 7) + 1).split('/')) {
    const part = decodeURIComponent(segment)
    if (!part || part === '.' || part === '..' || /[\x00-\x1f\x7f\\\/]/.test(part)) return false
  }
  return true
}

export class PersonalUpload {
  private platform: string
  private parent: string
  private session?: UploadSession
  private started: boolean = false
  private stopped: boolean = false
  private background: boolean = false
  private selecting: boolean = true
  private lifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => {
      this.background = true
      if (!this.selecting) this.cancel()
    },
    onApplicationForeground: () => { this.background = false }
  }

  constructor(platform: string, parent: string) {
    this.platform = platform
    this.parent = parent
  }

  static supports(platform: string): boolean {
    return platform === 'baidu' || platform === 'quark' || platform === 'uc'
  }

  cancel(): void {
    this.stopped = true
    this.session?.close()
  }

  async pickAndUpload(context: common.UIAbilityContext, progress: (value: UploadProgress) => void): Promise<string> {
    if (this.started || this.stopped) throw new Error('请重新选择文件')
    this.started = true
    const check = checkFor(this.platform)
    if (!check || !PersonalUpload.supports(this.platform) || !validParent(this.platform, this.parent)) {
      throw new Error('请在支持上传的个人网盘目录中选择文件')
    }
    const app = context.getApplicationContext()
    const current = AccountStore.watching(this.platform)
    let handle: fs.File | undefined
    let timer = -1
    try {
      app.on('applicationStateChange', this.lifecycle)
      const cookie = await accountCookie(check.origin)
      if (!cookie) throw new Error('login')
      if (!current()) throw new Error('account')
      if (this.stopped || this.background) throw new Error('cancel')
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      const picked = await new picker.DocumentViewPicker(context).select(options)
      if (!picked.length) return ''
      // On some devices the picker result precedes the foreground callback.
      // Never open a descriptor until our own UI is visible again.
      for (let n = 0; this.background && !this.stopped && n < 20; n++) {
        await new Promise<void>((resolve) => setTimeout(resolve, 50))
      }
      this.selecting = false
      if (this.stopped || this.background) throw new Error('cancel')
      if (picked.length !== 1 || !pickedUri(picked[0])) throw new Error('local')
      const session = new UploadSession(this.platform, this.parent, cookie, current)
      this.session = session
      await session.checkAccount()
      timer = setInterval(() => { if (!current()) session.close(true) }, 300)
      handle = await fs.open(picked[0], fs.OpenMode.READ_ONLY)
      session.check()
      const stat = await fs.stat(handle.fd)
      session.check()
      const file = new UploadFile(handle, stat, () => session.check(), progress)
      file.checking()
      await session.vacant(file)
      const start = Date.now()
      const baidu = this.platform === 'baidu'
      const sums = await file.hashes(baidu)
      if (Date.now() - start > 1000) await session.vacant(file)
      const id = baidu ? await uploadBaidu(session, file, sums, cookie) :
        await new QuarkUpload(session).upload(file, sums)
      await session.confirm(file, id)
      session.check()
      return file.name
    } catch (err) {
      const reason = this.background ? 'background' : this.stopped ? 'cancel' :
        !current() ? 'account' : (err as Error).message
      throw new Error(uploadError(reason, this.session?.submitted === true))
    } finally {
      if (timer !== -1) clearInterval(timer)
      this.session?.close()
      this.session = undefined
      try { app.off('applicationStateChange', this.lifecycle) } catch {}
      if (handle) {
        try { await fs.close(handle) } catch {}
      }
    }
  }
}
