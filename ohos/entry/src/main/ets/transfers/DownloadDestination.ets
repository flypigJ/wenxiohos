// AGPL-3.0-only. The picker is the only source of a folder grant. No display
// name, provider path or download URL is ever interpreted as a local URI.
import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { fileIo as fs, fileShare, picker } from '@kit.CoreFileKit'
import { batchName } from './Folder'
import { checkFolderUri, checkParts, ExportDirectory, FolderWriter, openFolder, Payload, sameSource, selectFolderUri, UUID } from './FolderWriter'
import { Download, SaveFolder } from './TransferModel'

function policy(uri: string): fileShare.PolicyInfo[] {
  checkFolderUri(uri)
  return [{ uri, operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE }]
}

function supportsPersistence(): boolean {
  return canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')
}

async function persisted(uri: string): Promise<boolean> {
  if (!supportsPersistence()) return false
  const results = await fileShare.checkPersistentPermission(policy(uri))
  return results.length === 1 && results[0] === true
}

export class DownloadDestination {
  // Never serialize a short-lived URI or treat its presence as authorization.
  private static session: Map<string, string> = new Map()
  private static blocked: Set<string> = new Set()
  private static active: Set<string> = new Set()
  private static activating: Map<string, Promise<void>> = new Map()

  static restore(rows?: SaveFolder[]): SaveFolder[] {
    if (!Array.isArray(rows)) return []
    const result: SaveFolder[] = []
    const seen = new Set<string>()
    const duplicate = new Set<string>()
    for (const row of rows) {
      if (!row || typeof row.id !== 'string' || !UUID.test(row.id) || typeof row.ino !== 'string' ||
        !/^\d{1,24}$/.test(row.ino) || typeof row.uri !== 'string' || typeof row.label !== 'string' ||
        !row.label || row.label.length > 255 || /[\\/\x00-\x1f\x7f]/.test(row.label)) continue
      if (seen.has(row.id)) {
        duplicate.add(row.id)
        continue
      }
      seen.add(row.id)
      if (row.uri) {
        try { checkFolderUri(row.uri) } catch { continue }
      } else DownloadDestination.blocked.add(row.id)
      result.push(row)
    }
    return result.filter((row: SaveFolder) => !duplicate.has(row.id))
  }

  static async choose(context: common.UIAbilityContext, current: () => boolean): Promise<SaveFolder | undefined> {
    const uri = await selectFolderUri(context)
    if (!uri || !current()) return undefined
    const dir = await openFolder(context, uri)
    const label = dir.path.slice(dir.path.lastIndexOf('/') + 1).replace(/[\u202a-\u202e\u2066-\u2069]/g, '')
    if (!current()) return undefined
    if (!label || label.length > 255 || !await fs.access(dir.path, fs.AccessModeType.READ_WRITE)) throw new Error('folder')
    await dir.check()
    if (!current()) return undefined
    const folder: SaveFolder = { id: util.generateRandomUUID(true), label, ino: String(dir.ino), uri: '' }
    if (supportsPersistence()) {
      try {
        if (!await persisted(uri)) {
          if (!current()) return undefined
          await fileShare.persistPermission(policy(uri))
        }
        // The picker has already made this grant active for this process.
        folder.uri = uri
        DownloadDestination.active.add(uri)
      } catch {} // The picker still grants access for this session.
    }
    if (!folder.uri) DownloadDestination.session.set(folder.id, uri)
    return folder
  }

  static label(folder: SaveFolder): string {
    if (DownloadDestination.blocked.has(folder.id)) return folder.label + '（请重新选择）'
    return folder.uri ? folder.label : folder.label + '（仅本次运行）'
  }

  static same(first: SaveFolder, second: SaveFolder): boolean {
    if (first.ino !== second.ino || !!first.uri !== !!second.uri) return false
    const uri = first.uri || DownloadDestination.session.get(first.id)
    return !!uri && uri === (second.uri || DownloadDestination.session.get(second.id))
  }

  static sharedSession(uri: string, folders: SaveFolder[]): boolean {
    return folders.some((row: SaveFolder) => !row.uri && DownloadDestination.session.get(row.id) === uri)
  }

  private static async activate(uri: string): Promise<void> {
    if (DownloadDestination.active.has(uri)) return
    let pending = DownloadDestination.activating.get(uri)
    if (!pending) {
      pending = fileShare.activatePermission(policy(uri)).then(() => {
        DownloadDestination.active.add(uri)
      }).finally(() => { DownloadDestination.activating.delete(uri) })
      DownloadDestination.activating.set(uri, pending)
    }
    await pending
  }

  private static async open(context: common.UIAbilityContext, folder: SaveFolder): Promise<ExportDirectory> {
    try {
      const uri = folder.uri || DownloadDestination.session.get(folder.id)
      if (!uri) throw new Error('folder')
      if (folder.uri) {
        if (!await persisted(uri)) throw new Error('revoked')
        await DownloadDestination.activate(uri)
      }
      const directory = await openFolder(context, uri)
      if (String(directory.ino) !== folder.ino) throw new Error('replaced')
      DownloadDestination.blocked.delete(folder.id)
      return directory
    } catch {
      DownloadDestination.blocked.add(folder.id)
      DownloadDestination.active.delete(folder.uri)
      throw new Error('folder')
    }
  }

  static async check(context: common.UIAbilityContext, folder: SaveFolder): Promise<void> {
    try { await DownloadDestination.open(context, folder) } catch {}
  }

  static async release(folder: SaveFolder, keep: SaveFolder[]): Promise<void> {
    const uri = folder.uri
    DownloadDestination.session.delete(folder.id)
    DownloadDestination.blocked.delete(folder.id)
    if (!uri || keep.some((row: SaveFolder) => row.uri === uri)) return
    try { await DownloadDestination.activating.get(uri) } catch {}
    // A one-off selection can point at the system's own persistent directory.
    // Retiring that selection must not revoke the automatic DOWNLOAD grant.
    try { await DownloadDestination.systemGrant } catch {}
    if (decodeURIComponent(uri) === DownloadDestination.systemUri) return
    DownloadDestination.active.delete(uri)
    if (supportsPersistence() && await persisted(uri)) {
      try { await fileShare.deactivatePermission(policy(uri)) } catch {}
      await fileShare.revokePermission(policy(uri))
    }
  }

  private static systemUri: string = ''
  private static systemGrant?: Promise<ExportDirectory>
  static systemReady: boolean = false

  // Only the system grant may be shared between unrelated downloads. Recheck
  // the directory before use, including after foreground/background changes.
  static async prepareSystem(context: common.UIAbilityContext): Promise<ExportDirectory> {
    const grant = DownloadDestination.systemGrant ?? DownloadDestination.systemDirectory(context)
    DownloadDestination.systemGrant = grant
    try {
      const dir = await grant
      await dir.check()
      if (DownloadDestination.systemGrant !== grant) throw new Error('folder')
      DownloadDestination.systemReady = true
      return dir
    } catch {
      if (DownloadDestination.systemGrant === grant) {
        DownloadDestination.systemGrant = undefined
        DownloadDestination.systemReady = false
      }
      throw new Error('folder')
    }
  }

  // DOWNLOAD is the phone's silent, per-application folder grant. Its physical
  // name belongs to the system. Never append the display label as a subfolder.
  private static async systemDirectory(context: common.UIAbilityContext): Promise<ExportDirectory> {
    const options = new picker.DocumentSaveOptions()
    options.pickerMode = picker.DocumentPickerMode.DOWNLOAD
    const uris = await new picker.DocumentViewPicker(context).save(options)
    if (uris.length !== 1) throw new Error('folder')
    const uri = uris[0].replace(/\/+$/, '')
    const dir = await openFolder(context, uri)
    DownloadDestination.systemUri = decodeURIComponent(uri)
    return dir
  }

  // These are real, empty directories from the completed listing. Never
  // manufacture a zero-byte transfer or rely on a display path as a grant.
  static async saveEmptyFolders(context: common.UIAbilityContext, folder: SaveFolder | undefined,
    paths: string[][], current: () => boolean): Promise<void> {
    if (!paths.length || paths.length > 10000) throw new Error('export-path')
    for (const parts of paths) checkParts(parts)
    const guard = (): void => { if (!current()) throw new Error('cancelled') }
    guard()
    const root = folder ? await DownloadDestination.open(context, folder) :
      await DownloadDestination.prepareSystem(context)
    const seen = new Map<string, ExportDirectory>()
    for (const parts of paths) {
      let parent = root
      let key = ''
      for (const part of parts) {
        guard()
        key += '/' + part
        const previous = seen.get(key)
        if (previous) parent = previous
        else {
          parent = await parent.child(part, guard)
          seen.set(key, parent)
        }
      }
      await parent.check()
      guard()
    }
  }

  static async save(context: common.UIAbilityContext, folder: SaveFolder | undefined, item: Download,
    current: () => boolean, commit: (name: string) => void): Promise<void> {
    const guard = (): void => { if (!current()) throw new Error('cancelled') }
    const separator = item.file.indexOf('_')
    if (separator < 1 || !UUID.test(item.file.slice(0, separator)) || item.file.slice(separator + 1) !== item.name ||
      !item.name || /[/\\\x00-\x1f\x7f]/.test(item.name) || !Number.isSafeInteger(item.received) ||
      item.received < 0 || item.total !== item.received || item.expectedSize > 0 && item.expectedSize !== item.received) {
      throw new Error('export-source')
    }
    const parts = item.batchId && item.safePath ? item.safePath : [batchName(item.name)]
    checkParts(parts)
    const home = new ExportDirectory(context.filesDir, await fs.lstat(context.filesDir))
    const path = context.filesDir + '/transfers'
    const downloads = new ExportDirectory(path, await fs.lstat(path), home)
    const cache = new ExportDirectory(context.cacheDir, await fs.lstat(context.cacheDir))
    const entry: Payload = { path: path + '/' + item.file, parts: [parts[parts.length - 1]], bytes: item.received }
    const stat = await fs.lstat(entry.path)
    if (!sameSource(entry, stat)) throw new Error('export-source')
    entry.stat = stat
    guard()
    if (folder ? item.systemFolder || item.folderId !== folder.id : item.systemFolder !== true || item.folderId !== undefined) {
      throw new Error('folder')
    }
    const root = folder ? await DownloadDestination.open(context, folder) :
      await DownloadDestination.prepareSystem(context)
    guard()
    let parent = root
    for (const part of parts.slice(0, -1)) {
      guard()
      parent = await parent.child(part, guard)
    }
    const writer = new FolderWriter(parent, cache, downloads, guard)
    await writer.copy(entry, async (name: string): Promise<void> => {
      // The system grant can be revoked while staging a large file.
      if (folder) {
        const now = await DownloadDestination.open(context, folder)
        if (now.path !== root.path) throw new Error('folder')
      }
      await root.check()
      guard()
      commit(name)
    })
  }
}
