// AGPL-3.0-only. Construct only after the user confirms a destination.
import { common } from '@kit.AbilityKit'
import { classify, hostOf, Link } from '../../core/Links'
import { Options } from '../../transfers/TransferModel'
import { CopyBinding } from '../AccountStore'
import { shareDownload, temporaryDownload } from '../Capabilities'
import { DriveFile } from '../Files'
import { CopySource } from './CopySource'
import { CopyTree } from './CopyTree'
import { DriveCopy } from './DriveCopy'
import { shareEntry, ShareOrigin } from './ShareOrigin'

export function shareCopySelection(file: DriveFile, platform: string = ''): boolean {
  return shareEntry(file, platform)
}

export function createShareCopy(context: common.UIAbilityContext, link: Link, path: DriveFile[],
  file: DriveFile, options: Options, current: () => boolean, binding: CopyBinding): CopySource {
  if (!current() || !binding.valid() || binding.platform === link.platform) throw new Error('请重新选择目标账号')
  if (!link.url || classify(hostOf(link.url)) !== link.platform ||
    (!shareDownload(link.platform) && !(temporaryDownload(link.platform) && options.temporaryShares) &&
      !(link.platform === 'ilanzou' && file.folder) && !file.download)) throw new Error('此分享暂不支持跨网盘复制')
  // Keep a private copy of the chosen route. Never retain mutable page state,
  // old per-file download links or account settings from unrelated providers.
  const route: Link = { platform: link.platform, url: link.url, code: link.code, label: '', name: '' }
  const config = new Options()
  config.wifi = options.wifi
  config.quarkFast = false
  config.quarkGuest = options.quarkGuest
  config.ucGuest = options.ucGuest
  config.temporaryShares = options.temporaryShares
  let source: ShareOrigin
  try { source = new ShareOrigin(route, path, file, config, current, binding) }
  catch { throw new Error('请确认分享允许复制，且原文件大小可核实') }
  const parent = source.path.length ? source.path[source.path.length - 1].id : ''
  if (file.folder) return new CopyTree(context, link.platform, parent, source.selected, config.wifi, current, binding, source)
  return new DriveCopy(context, link.platform, parent, source.selected, config.wifi, current, binding, source)
}
