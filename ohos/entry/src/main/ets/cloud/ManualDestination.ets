import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { Secrets } from '../core/Secrets'
import { AccountRow, AccountStore, CopyBinding } from './AccountStore'
import { DriveLogin } from './DriveLogin'
import { DriveFile } from './Files'
import { Personal } from './Personal'

interface RememberedTrail {
  path: DriveFile[]
  levels: DriveFile[][]
  rows: DriveFile[]
  unavailable: boolean
}

const changedAccount = '转存账号已变更，请重新选择'
const selectorLength = 14

function digest(value: string): string {
  const stream = hash.createHash('sha256')
  stream.update(new util.TextEncoder().encodeInto(value).buffer as ArrayBuffer)
  return stream.digest().toLowerCase()
}

// Prefixes locate candidates in fresh listings. Only the full chained digest
// confirms a path. Even 64 levels fit into one device-only 1024-byte asset.
function step(previous: string, platform: string, folder: DriveFile): string {
  return digest(JSON.stringify([previous, folder.id, folder.name, folder.spaceId ?? '',
    folder.space === true, platform === 'baidu' ? folder.grant ?? '' : '']))
}

// This handle belongs to one manual save sheet. It never selects an account
// in the account store, and does not own the caller's original reader.
export class ManualDestination {
  private readonly platform: string
  private readonly original: Personal
  private readonly sourceId: string
  private readonly active: () => boolean
  private closed: boolean = false
  owner: Personal
  binding?: CopyBinding

  constructor(platform: string, owner: Personal, active: () => boolean) {
    this.platform = platform
    this.original = owner
    this.owner = owner
    this.sourceId = AccountStore.ownerId(platform)
    this.active = active
  }

  close(): void {
    this.closed = true
    if (this.owner !== this.original) this.owner.close()
    this.owner = this.original
    this.binding = undefined
  }

  private initial(): boolean {
    return !this.closed && this.active() && AccountStore.ownerId(this.platform) === this.sourceId
  }

  current(owner: Personal): boolean {
    return this.owner === owner && this.initial() && (this.binding ? this.binding.valid() : owner === this.original)
  }

  choices(): AccountRow[] {
    if (!this.sourceId || !this.initial()) return []
    const active: AccountRow = { id: this.sourceId, title: AccountStore.ownerTitle(this.platform, this.sourceId),
      selected: true, expired: false }
    // Only accounts with distinct, verifiable service identities can switch.
    return [active].concat(AccountStore.copyRows(this.platform, this.platform))
  }

  async select(id: string): Promise<void> {
    if (!this.initial() || !id) throw new Error(changedAccount)
    const previous = this.owner
    if (id === this.sourceId) {
      this.owner = this.original
      this.binding = undefined
    } else {
      const binding = AccountStore.bindCopy(this.platform, id, this.platform)
      const owner = await DriveLogin.open(this.platform, binding)
      if (!owner || !this.initial() || this.owner !== previous || !binding.valid()) {
        owner?.close()
        throw new Error(changedAccount)
      }
      this.owner = owner
      this.binding = binding
    }
    if (previous !== this.original) previous.close()
  }

  async verify(owner: Personal): Promise<void> {
    if (!this.current(owner)) throw new Error(changedAccount)
    const binding = this.binding
    if (!binding) return
    const subject = await owner.identify()
    if (!this.current(owner) || binding !== this.binding || !AccountStore.verifyCopy(binding, subject)) {
      throw new Error(changedAccount)
    }
  }

  private key(): string {
    const id = this.binding?.ownerId ?? this.sourceId
    return id ? 'destination.' + digest(JSON.stringify([this.platform, id])) : ''
  }

  async remember(owner: Personal, path: DriveFile[]): Promise<void> {
    if (!this.current(owner) || path.length > 64) return
    try {
      const key = this.key()
      if (!key) return
      if (!path.length) { await Secrets.remove(key); return }
      let proof = key
      let hints = ''
      for (const folder of path) {
        if (!folder.id || !folder.folder || folder.readOnly) return
        proof = step(proof, this.platform, folder)
        hints += proof.slice(0, selectorLength)
      }
      await Secrets.put(key, hints + '.' + proof)
    } catch {
      // Local preference storage can never turn a confirmed save into a retry.
    }
  }

  async recall(owner: Personal, root: DriveFile[], active: () => boolean): Promise<RememberedTrail> {
    const fallback: RememberedTrail = { path: [], levels: [], rows: root, unavailable: false }
    try {
      const key = this.key()
      if (!key || !active() || !this.current(owner)) return fallback
      const saved = await Secrets.read(key)
      if (!saved) return fallback
      fallback.unavailable = true
      if (!/^(?:[a-f0-9]{14}){1,64}\.[a-f0-9]{64}$/.test(saved)) return fallback
      const hints = saved.split('.')[0]
      const path: DriveFile[] = []
      const levels: DriveFile[][] = []
      let rows = root
      let proof = key
      for (let i = 0; i < hints.length; i += selectorLength) {
        if (!active() || !this.current(owner)) throw new Error(changedAccount)
        const hint = hints.slice(i, i + selectorLength)
        const folders = rows.filter((f: DriveFile) => f.folder)
        let next: DriveFile | undefined
        for (let n = 0; n < folders.length; n++) {
          // A root can have thousands of folders. Let Back or dismissal
          // invalidate the scan before reading another level.
          if (n > 0 && n % 128 === 0) {
            await new Promise<void>((resolve) => setTimeout(resolve, 0))
            if (!active() || !this.current(owner)) throw new Error(changedAccount)
          }
          const folder = folders[n]
          if (folder.readOnly || !folder.id || !step(proof, this.platform, folder).startsWith(hint)) continue
          if (next) return fallback
          next = folder
        }
        if (!next || folders.filter((f: DriveFile) => f.id === next?.id).length !== 1) return fallback
        proof = step(proof, this.platform, next)
        if (i + selectorLength === hints.length && !saved.endsWith('.' + proof)) return fallback
        path.push(next)
        levels.push(folders)
        rows = await owner.list(next.id)
      }
      return { path, levels, rows, unavailable: false }
    } catch (err) {
      if (DriveLogin.expired(err as Error) || !active() || !this.current(owner)) throw err as Error
      return fallback
    }
  }
}
