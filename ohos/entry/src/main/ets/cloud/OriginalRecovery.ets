// AGPL-3.0-only. A cold start must be able to identify a private
// original without remembering its path, login, share link or media URL.
import { hash } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { MediaRefresh, MediaSourceTicket } from '../media/MediaFormat'
import { Download } from '../transfers/TransferModel'
import { AccountStore } from './AccountStore'
import { DriveFile } from './Files'
import { originalStamp, reopenOriginal, validOriginalStamp } from './OriginalStamp'
import { TemporaryCopies } from './TemporaryCopies'

export interface OriginalHint {
  file: DriveFile
  path: DriveFile[]
}

function downloadBinding(item: Download, tid: string, file: string, receipt: string, stamp: string, route: string): string {
  const key = hash.createHash('sha256')
  const record = JSON.stringify([item.platform, item.owner, item.temporary || '', item.expectedSize,
    item.wifi, tid, file, receipt, stamp])
  key.update(new util.TextEncoder().encodeInto(route ? route + ':' + record : record).buffer as ArrayBuffer)
  return key.digest().toLowerCase()
}

// The queue receives this object after the account database opens. It
// can validate a persisted mark before the temporary journal is ready.
// The journal is consulted again only when a replacement is requested.
export class OriginalRecovery {
  private bind(item: Download, tid: string, file: string, stamp: string, receipt: string, route: string = ''): string {
    return stamp + '#' + receipt + '#' + (route ? route + '#' : '') +
      downloadBinding(item, tid, file, receipt, stamp, route)
  }

  capture(item: Download, hint: OriginalHint): string {
    if (hint.file.bytes !== item.expectedSize || !item.owner || !item.file || !item.tid) return ''
    try {
      const receipt = item.temporary ? TemporaryCopies.originalReceipt(item, true) : ''
      if (item.temporary && !receipt) return ''
      const stamp = originalStamp(item.platform, item.owner, hint.path, hint.file, item.temporary)
      const route = item.platform === 'quark' && item.fast && item.rangeLanes > 1 && !item.limit &&
        item.expectedSize >= 16 * 1024 * 1024 ? 'ranges' : ''
      return stamp && validOriginalStamp(stamp) ? this.bind(item, item.tid, item.file, stamp, receipt, route) : ''
    } catch { return '' }
  }

  valid(item: Download): boolean {
    const mark = item.original
    if (typeof mark !== 'string' || !mark || mark.length > 4500 || !item.owner || !item.platform ||
      !item.file || !item.tid || item.tid.startsWith('hls-') ||
      !Number.isSafeInteger(item.expectedSize) || item.expectedSize <= 0) return false
    try {
      const parts = mark.split('#')
      const route = parts.length === 4 ? parts[2] : ''
      if (parts.length !== 3 && (parts.length !== 4 || item.platform !== 'quark' ||
        (route !== 'ranges' && route !== 'single')) || !validOriginalStamp(parts[0]) ||
        (item.temporary ? !/^[0-9a-f]{64}$/.test(parts[1]) : !!parts[1])) return false
      if (route === 'single' && (!item.sourceExpired || item.fast || item.rangeMode !== 'manual' ||
        item.rangeLanes !== 1 || item.limit)) return false
      return this.bind(item, item.tid, item.file, parts[0], parts[1], route) === mark
    } catch { return false }
  }

  // Only a still range-owned Quark reservation may transition to a single
  // ordinary range. A system-owned reservation permanently loses the marker.
  rangeOwner(item: Download): boolean {
    return !!item.original?.includes('#ranges#') && this.valid(item)
  }

  singleOwner(item: Download): boolean {
    return !!item.original?.includes('#single#') && this.valid(item)
  }

  leaveFastRanges(item: Download, single: boolean): string {
    if (!this.rangeOwner(item)) return ''
    if (single && (!item.sourceExpired || item.fast || item.rangeMode !== 'manual' ||
      item.rangeLanes || item.limit || item.rangeReason !== 'manual-single')) return ''
    const parts = item.original!.split('#')
    return this.bind(item, item.tid, item.file, parts[0], parts[1], single ? 'single' : '')
  }

  // Swapping an empty failed system reservation also changes its sandbox
  // filename. The old binding must not be usable for the replacement.
  renamed(item: Download, tid: string, file: string): string {
    if (!this.valid(item) || !tid || tid === item.tid || tid.startsWith('hls-') || !file || file === item.file) return ''
    const parts = item.original!.split('#')
    return this.bind(item, tid, file, parts[0], parts[1])
  }

  refresh(item: Download, unique: () => boolean): MediaRefresh | undefined {
    if (!this.valid(item)) return undefined
    const platform = item.platform
    const owner = item.owner
    const size = item.expectedSize
    const temporary = item.temporary || ''
    const parts = item.original!.split('#')
    const stamp = parts[0]
    const receipt = parts[1]
    return async (current: () => boolean, register?: (cancel: () => void) => void,
      fast: boolean = false): Promise<MediaSourceTicket> => {
      const watching = AccountStore.watching(platform)
      const eligible = (): boolean => current() && watching() && unique() &&
        AccountStore.ownerId(platform) === owner && AccountStore.downloadId(platform) === owner &&
        !AccountStore.expired(platform) && item.platform === platform && item.owner === owner &&
        item.expectedSize === size && (item.temporary || '') === temporary
      const check = (): void => {
        if (!eligible() || !this.valid(item) || !item.original!.startsWith(stamp + '#' + receipt + '#') ||
          temporary && TemporaryCopies.originalReceipt(item, false) !== receipt) throw new Error('原文件或账号已变化')
      }
      check()
      const renew = reopenOriginal(platform, owner, stamp, size, temporary)
      if (!renew) throw new Error('无法确认原文件')
      const ticket = await renew(eligible, register, fast)
      check()
      return ticket
    }
  }
}
