// A foreground queue scoped to this process, independent of any ArkUI page.
// No URI, credential, upload ticket or file content enters transfer history.
import { ApplicationStateChangeCallback, common } from '@kit.AbilityKit'
import { picker } from '@kit.CoreFileKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { AccountStore } from '../AccountStore'
import { uploadAccess, uploadParent } from './UploadSession'
import { CopySource } from '../copy/CopySource'
import { BAIDU_BLOCK, MAX_PART, uploadSupported, validName, validParent } from './UploadFile'
import { UploadSelection } from './UploadSelection'
import { uploadError } from './PersonalUpload'
import { UploadRow, UploadTask, uploadKey, copyCurrent } from './UploadTask'

export { UploadRow }

type Changed = (rows: UploadRow[]) => void
type Saved = (platform: string, parent: string) => void
const MAX_SELECTION = 500

export class UploadQueue {
  private static jobs: UploadTask[] = []
  private static changes: Set<Changed> = new Set()
  private static saved: Set<Saved> = new Set()
  private static unconfirmed: Set<string> = new Set()
  private static serial: number = 0
  private static picking: boolean = false
  private static working: boolean = false
  private static foreground: boolean = true
  private static app?: common.ApplicationContext
  private static timer: number = -1
  private static lifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => {
      UploadQueue.foreground = false
      for (const task of UploadQueue.jobs) {
        if (task.running) task.stop('background')
      }
    },
    onApplicationForeground: () => {
      UploadQueue.foreground = true
      for (const task of UploadQueue.jobs) task.start(true)
      UploadQueue.collect()
      UploadQueue.publish()
      UploadQueue.pump()
    }
  }

  static supports(platform: string): boolean {
    return uploadSupported(platform)
  }

  static supportsFolder(platform: string): boolean {
    return UploadQueue.supports(platform) && deviceInfo.sdkApiVersion >= 26 &&
      canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')
  }

  static rows(): UploadRow[] {
    return UploadQueue.jobs.filter((task: UploadTask) => !task.removed)
      .map((task: UploadTask) => task.snapshot()).reverse()
  }

  static watch(handler: Changed): () => void {
    UploadQueue.changes.add(handler)
    handler(UploadQueue.rows())
    return (): void => { UploadQueue.changes.delete(handler) }
  }

  static onSaved(handler: Saved): () => void {
    UploadQueue.saved.add(handler)
    return (): void => { UploadQueue.saved.delete(handler) }
  }

  private static publish(): void {
    if (!UploadQueue.foreground) return
    UploadQueue.changes.forEach((handler: Changed) => {
      try { handler(UploadQueue.rows()) } catch {}
    })
  }

  private static confirmed(task: UploadTask, parent: string): void {
    if (!UploadQueue.foreground || task.removed || task.revoked()) return
    UploadQueue.saved.forEach((handler: Saved) => {
      try { handler(task.platform, parent) } catch {}
    })
  }

  private static collect(): void {
    UploadQueue.jobs = UploadQueue.jobs.filter((item: UploadTask) => !item.removed || item.running)
    if (UploadQueue.picking || UploadQueue.jobs.some((item: UploadTask) => item.pending())) return
    if (UploadQueue.timer !== -1) clearInterval(UploadQueue.timer)
    UploadQueue.timer = -1
    if (!UploadQueue.foreground) return
    try { UploadQueue.app?.off('applicationStateChange', UploadQueue.lifecycle) } catch {}
    UploadQueue.app = undefined
  }

  private static observe(context: common.UIAbilityContext): void {
    if (UploadQueue.app) return
    const app = context.getApplicationContext()
    app.on('applicationStateChange', UploadQueue.lifecycle)
    UploadQueue.app = app
    UploadQueue.foreground = true
    // The account store's generation is checked without polling cookies.
    // Closing the active session here also interrupts an outstanding PUT.
    UploadQueue.timer = setInterval(() => {
      if (!UploadQueue.foreground) return
      let changed = false
      for (const job of UploadQueue.jobs) {
        if (job.revoked()) job.stop('account')
        else if (job.networkInterrupted()) job.stop('copy-wifi')
        else continue
        changed = true
      }
      if (changed) {
        UploadQueue.collect()
        UploadQueue.publish()
      }
    }, 400)
  }

  static async pick(context: common.UIAbilityContext, platform: string, parent: string,
    folder: boolean = false, workspace: string = ''): Promise<number> {
    return UploadQueue.enqueue(context, platform, parent, folder, workspace)
  }

  static async copy(context: common.UIAbilityContext, platform: string, parent: string,
    sources: CopySource[], workspace: string = ''): Promise<number> {
    if (!sources.length) return 0
    if (sources.length > MAX_SELECTION) throw new Error(uploadError('copy-limit', false))
    // Check the known target limits before spending bandwidth or local space.
    let limit = MAX_PART * 10000
    if (platform === 'baidu') limit = BAIDU_BLOCK * 10000
    if (['aliyun', 'xunlei', 'pikpak', 'guangya', 'feijipan'].includes(platform)) limit = MAX_PART * 9000
    if (platform === 'ilanzou') limit = 8 * 1024 * 1024 * 10000
    if (platform === 'tianyi') limit = 10 * 1024 * 1024 * 10000
    if (platform === 'pan115') limit = 5 * 1024 * 1024 * 1024
    if ((platform === 'lanzou' || platform === 'pan115') && deviceInfo.sdkApiVersion < 26) limit = MAX_PART
    for (const source of sources) {
      if (!validName(source.name)) throw new Error(uploadError('name', false))
      if (!Number.isSafeInteger(source.bytes) || source.bytes <= 0) throw new Error(uploadError('copy-reply', false))
      if (source.bytes > limit) throw new Error(uploadError('large', false))
    }
    return UploadQueue.enqueue(context, platform, parent, false, workspace, sources.slice())
  }

  private static async enqueue(context: common.UIAbilityContext, platform: string, parent: string,
    folder: boolean, workspace: string, sources?: CopySource[]): Promise<number> {
    if (platform === 'ctfile' && !/^[1-9]\d{0,31}$/.test(workspace)) throw new Error(uploadError('space', false))
    if (!UploadQueue.supports(platform) || !validParent(platform, parent)) throw new Error('请重新进入个人网盘')
    if (platform === 'baidu' && parent !== '0' && parent !== '/' && !/^[1-9]\d{0,31}$/.test(workspace)) {
      throw new Error(uploadError('replaced', false))
    }
    if (folder && !UploadQueue.supportsFolder(platform)) throw new Error(uploadError('capability', false))
    if (UploadQueue.picking) throw new Error('正在选择文件')
    const current = AccountStore.watching(platform)
    const guard = (): void => {
      if (!UploadQueue.foreground) throw new Error('background')
      if (!current() || (sources && !sources.every((source: CopySource) => copyCurrent(source)))) throw new Error('account')
    }
    UploadQueue.picking = true
    try {
      UploadQueue.observe(context)
      guard()
      const secret = await uploadAccess(platform)
      guard()
      if (!secret) throw new Error('login')
      const destination = await uploadParent(platform, parent, secret)
      guard()
      // A refreshed login must not unlock an uncertain write by the same
      // person. The original web profile has no stable local account id.
      const scope = uploadKey(platform + '\n' + (AccountStore.ownerId(platform) || 'web-profile'))
      const binding = uploadKey(platform + '\n' + secret)
      const pending: UploadTask[] = []
      const targets = new Set<string>()
      const add = (selection: UploadSelection | CopySource): void => {
        const id = 'upload-' + (++UploadQueue.serial)
        const task = new UploadTask(id, platform, destination, selection, binding, current, UploadQueue.unconfirmed, scope, workspace)
        if (UploadQueue.unconfirmed.has(task.target)) throw new Error('pending')
        if (targets.has(task.target) || UploadQueue.jobs.some((item: UploadTask) =>
          item.target === task.target && (item.pending() || item.running))) throw new Error('repeat')
        targets.add(task.target)
        pending.push(task)
      }
      if (sources) {
        for (const source of sources) add(source)
      } else {
        const options = new picker.DocumentSelectOptions()
        options.maxSelectNumber = folder ? 1 : MAX_SELECTION
        if (folder) options.selectMode = picker.DocumentSelectMode.FOLDER
        const picked = await new picker.DocumentViewPicker(context).select(options)
        if (!picked.length) return 0
        if (picked.length > options.maxSelectNumber) throw new Error('tree')
        for (let i = 0; !UploadQueue.foreground && i < 20; i++) {
          await new Promise<void>((resolve) => setTimeout(resolve, 50))
        }
        guard()
        if (await uploadAccess(platform, secret) !== secret) throw new Error('account')
        for (const uri of new Set<string>(picked)) {
          guard()
          add(await UploadSelection.inspect(uri, folder, guard))
        }
      }
      guard()
      if (await uploadAccess(platform, secret) !== secret) throw new Error('account')
      guard()
      UploadQueue.jobs = UploadQueue.jobs.concat(pending)
      UploadQueue.publish()
      UploadQueue.pump()
      return pending.length
    } catch (err) {
      throw new Error(uploadError(current() ? (err as Error).message : 'account', false))
    } finally {
      UploadQueue.picking = false
      UploadQueue.collect()
    }
  }

  static pause(id: string): void {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (!task || (!task.running && !task.queued)) return
    task.stop('pause')
    UploadQueue.publish()
  }

  static start(id: string): void {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (!task || !UploadQueue.foreground) return
    task.start()
    UploadQueue.collect()
    UploadQueue.publish()
    UploadQueue.pump()
  }

  static remove(id: string): void {
    const task = UploadQueue.jobs.find((item: UploadTask) => item.id === id)
    if (!task) return
    task.stop('remove')
    UploadQueue.collect()
    UploadQueue.publish()
  }

  // Serialize writes so a second selection can never race an unconfirmed
  // create. A paused job releases its place to the next item.
  private static async pump(): Promise<void> {
    if (UploadQueue.working || !UploadQueue.foreground) return
    UploadQueue.working = true
    try {
      while (UploadQueue.foreground) {
        const task = UploadQueue.jobs.find((item: UploadTask) => item.queued && !item.removed)
        if (!task) break
        await task.run(() => UploadQueue.publish(), (parent: string) => UploadQueue.confirmed(task, parent))
        if (UploadQueue.foreground) task.start(true)
        UploadQueue.collect()
        UploadQueue.publish()
      }
    } finally {
      UploadQueue.working = false
    }
  }
}
