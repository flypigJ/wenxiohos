// AGPL-3.0-only. Local target decoding from lib/data/cloud_command_resolver.dart.
// Opaque commands require a provider-issued application key. Browser sign-in
// cannot replace it. Only decode a share that is already present in the text.
import { Link, parseLinks } from '../core/Links'

interface CommandShare {
  pwd_id?: string
  passcode?: string
}

interface QuarkParams {
  query?: CommandShare
}

interface CommandPayload {
  params?: QuarkParams
  additionProps?: CommandShare
}

export function localCommandHint(platform: string): string {
  const name = platform === 'quark' ? '夸克网盘' : 'UC 网盘'
  return '暂不支持纯口令，请在' + name + '选择“复制链接”后粘贴'
}

function deepShare(platform: string, uri: string): CommandShare {
  const match = platform === 'quark' ? /^quark:\/\/share\/?\?qk_params=([^&#]+)$/.exec(uri) :
    /^uc:\/\/share\/?\?clouddrive_params=([^&#]+)$/.exec(uri)
  if (!match) throw new Error('请检查分享链接')
  try {
    // Form-encoded query values are decoded exactly once. A literal %2B in
    // the extraction code must remain %2B after unwrapping the JSON.
    const raw = decodeURIComponent(match[1].replace(/\+/g, ' '))
    const payload = JSON.parse(raw) as CommandPayload
    const share = platform === 'quark' ? payload.params?.query : payload.additionProps
    if (share) return share
  } catch {}
  throw new Error('未识别到有效的分享链接')
}

function webShare(uri: string, host: string): CommandShare {
  const match = /^(?:https:\/\/)?([a-z0-9.-]+)\/s\/([A-Za-z0-9_-]{1,128})\/?(?:[?#]([^#]+))?$/.exec(uri)
  if (!match || match[1] !== host) throw new Error('请检查分享链接和所选网盘')
  const share: CommandShare = { pwd_id: match[2] }
  if (match[3]) {
    for (const field of match[3].split('&')) {
      if (/^(?:way|fr|entry)=[A-Za-z0-9_-]{1,64}$/.test(field)) continue
      const code = /^(?:pwd|passcode|password|pass)=([A-Za-z0-9]{1,12})$/.exec(field)
      if (!code || share.passcode !== undefined) throw new Error('请检查分享链接中的参数')
      share.passcode = code[1]
    }
  }
  return share
}

export function localCloudCommand(platform: string, text: string): Link {
  if (platform !== 'quark' && platform !== 'uc') throw new Error('请选择夸克网盘或 UC 网盘')
  if (!text.trim() || text.length > 2000) throw new Error('请粘贴一条 2000 字以内的分享')
  const host = platform === 'quark' ? 'pan.quark.cn' : 'drive.uc.cn'
  // Match complete destinations, never a provider URL embedded in a redirect.
  const pattern = /(?:[a-z][a-z0-9+.-]*:\/\/|[a-z0-9][a-z0-9.-]*\.[a-z]{2,}\/)[^\s<>"'，。；！、【】《》「」“”‘’\u200b]+/ig
  const token = pattern.exec(text)
  if (!token) throw new Error(localCommandHint(platform))
  const before = text.slice(0, token.index)
  const after = text.slice(pattern.lastIndex)
  if (pattern.exec(text) || /[A-Za-z0-9_@%\/.?&=+\\#-]$/.test(before) ||
    (before.endsWith(':') && !/(?:链接|地址|分享|口令):$/.test(before))) throw new Error('请只保留一条完整的分享链接')
  const uri = token[0].replace(/[.,;!)）\]}]+$/, '')
  const share = /^(?:quark|uc):/.test(uri) ? deepShare(platform, uri) : webShare(uri, host)
  const id = share.pwd_id
  if (typeof id !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(id) ||
    (share.passcode !== undefined && (typeof share.passcode !== 'string' ||
      !/^[A-Za-z0-9._+%~-]{0,128}$/.test(share.passcode)))) throw new Error('分享编号或提取码无效')
  let code = share.passcode ?? ''
  // Match the upstream four-character prose rule. Do not mistake an account
  // password label, a query parameter on another line, or "http" for a code.
  const labels = /(?:^|[\s，。；、【（(])(?:提取码|访问码|密码|pwd)\s*(?:为|是)?\s*[:：=]?\s*[【\[(（]?\s*(?!http)([A-Za-z0-9]{4})(?![A-Za-z0-9_%-])/ig
  const rest = before + '\n' + after
  let label = labels.exec(rest)
  while (label) {
    if (code && code !== label[1]) throw new Error('提取码不一致，请只保留一条分享')
    code = label[1]
    label = labels.exec(rest)
  }
  const link = parseLinks('https://' + host + '/s/' + id)[0]
  if (!link || link.platform !== platform) throw new Error('网盘来源不匹配')
  link.code = code
  return link
}
