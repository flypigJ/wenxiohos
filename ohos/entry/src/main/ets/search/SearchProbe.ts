// Anonymous, read-only subset of z7786/wenxi a2d9f03
// lib/data/resource_link_probe.dart. No user URL is ever used as a request.
import { aliyunShareRoute, classify, hostOf, publicShareRoute } from '../core/Links'
import { SearchHit } from './Lookup'

export enum SearchHealth {
  Unchecked,
  Valid,
  Unknown,
  Invalid
}

export const SEARCH_BATCH: number = 15

// A provider home page or sign-in form is not a natively browsable share.
// Recognizing a path locally neither verifies its availability nor permits
// a request. Only the separate, narrower probe whitelist can do that.
export function nativeShare(url: string): boolean {
  if (!url.startsWith('https://') || url.length > 560) return false
  const host = hostOf(url)
  if (!host) return false
  const platform = classify(host)
  if (platform === 'aliyun') return !!aliyunShareRoute(url)
  if (!url.startsWith('https://' + host + '/')) return false
  if ((platform === 'feijipan' || platform === 'c139') && publicShareRoute(url)) return true
  const path = url.slice(8 + host.length)
    .replace(/[?#](?:pwd|passcode|pass_code|password|pass|accessCode)=([a-z0-9]{1,12})$/i, '')
  switch (platform) {
    case 'baidu': return host === 'pan.baidu.com' && (/^\/s\/1[\w-]{1,255}\/?$/.test(path) ||
      /^\/share\/init\?surl=[\w-]{1,128}(?:&pwd=[A-Za-z0-9]{1,12})?$/.test(path))
    case 'pan123': return /^\/s\/[\w-]+\/?$/.test(path)
    case 'c139': return /^\/w\/(?:i\/)?[\w-]+\/?$/.test(path)
    case 'tianyi': return host === 'cloud.189.cn' && /^\/(?:t\/|web\/share\?code=)[A-Za-z0-9]+\/?$/.test(path)
    case 'weiyun': return host === 'share.weiyun.com' && /^\/(?:s\/)?[\w-]{1,128}\/?$/.test(path)
    case 'ctfile': return /^\/(?:f|file|d|dir|s)\/[\w-]+\/?$/.test(path)
    case 'lanzou': return /^\/[A-Za-z0-9_-]{5,128}\/?$/.test(path)
    case 'feijipan': return /^\/s\/[A-Za-z0-9]{4,64}\/?(?:\?code=[A-Za-z0-9]{4})?$/.test(path)
    case 'ilanzou': return /^\/s\/[\w-]{2,128}\/?(?:\?code=[A-Za-z0-9]{4})?$/.test(path)
    case 'wopan': return /^\/(?:s\/[\w-]+\/?|\?(?:shareId|surl)=[\w-]+(?:&shareCode=[\w-]+)?)$/.test(path)
    case 'pan115': return /^\/s\/[A-Za-z0-9]+\/?$/.test(path)
    case 'quark': return host === 'pan.quark.cn' && /^\/s\/[\w-]+\/?$/.test(path)
    case 'uc': return host === 'drive.uc.cn' && /^\/s\/[\w-]+\/?$/.test(path)
    case 'xunlei': return /^(?:pan\.)?xunlei\.com$/.test(host) && /^\/s\/[\w-]{1,128}\/?$/.test(path)
    case 'guangya':
    case 'pikpak': return /^\/s\/[\w-]+\/?$/.test(path)
    default: return false
  }
}

export interface Probe {
  provider: string
  endpoint: string
  headers: Record<string, string>
}

// The anonymous checks are single GETs. Skip protected shares outright.
// A signed URL is never trimmed to manufacture a probe target.
export function probeFor(hit: SearchHit): Probe | undefined {
  const url = hit.link
  if (hit.pass || url.length > 512 || /[?#%\\\s\x00-\x1f\x7f]/.test(url)) return undefined
  const headers: Record<string, string> = { 'Accept': 'application/json', 'User-Agent': 'wenxiohos' }
  const baidu = /^https:\/\/pan\.baidu\.com\/s\/1([A-Za-z0-9_-]{1,255})\/?$/.exec(url)
  if (baidu) {
    const endpoint = 'https://pan.baidu.com/share/list?web=1&page=1&num=1&order=time&desc=1&showempty=0&root=1&clienttype=0&shorturl=' + baidu[1]
    headers['Referer'] = 'https://pan.baidu.com/s/1' + baidu[1]
    return { provider: 'baidu', endpoint, headers }
  }
  const pan = /^https:\/\/(?:(?:www\.)?(?:123pan\.(?:com|cn)|123(?:684|865)\.com|123912\.(?:cn|com))|yun\.123pan\.cn)\/s\/([A-Za-z0-9_-]{1,128})\/?$/.exec(url)
  if (pan) {
    const endpoint = 'https://yun.123pan.cn/b/api/share/get?limit=1&next=0&orderBy=file_name&orderDirection=asc&ParentFileId=0&Page=1&shareKey=' + pan[1]
    headers['Referer'] = 'https://www.123pan.com/'
    return { provider: 'pan123', endpoint, headers }
  }
  const cloud = /^https:\/\/cloud\.189\.cn\/t\/([A-Za-z0-9]{1,128})\/?$/.exec(url)
  if (cloud) {
    const endpoint = 'https://cloud.189.cn/api/open/share/getShareInfoByCodeV2.action?shareCode=' + cloud[1]
    headers['Sign-Type'] = '1'
    headers['Referer'] = 'https://cloud.189.cn/web/'
    return { provider: 'tianyi', endpoint, headers }
  }
  const thunder = /^https:\/\/pan\.xunlei\.com\/s\/([A-Za-z0-9_-]{1,128})\/?$/.exec(url)
  if (thunder) {
    const endpoint = 'https://api-pan.xunlei.com/drive/v1/share?limit=1&share_id=' + thunder[1]
    headers['Origin'] = 'https://pan.xunlei.com'
    headers['Referer'] = 'https://pan.xunlei.com/'
    return { provider: 'xunlei', endpoint, headers }
  }
  return undefined
}

type ProbeData = Record<string, Object>

function flag(value: Object): boolean {
  return value === 1 || value === true || value === '1' || value === 'true'
}

function positiveId(id: Object): boolean {
  return typeof id === 'number' && id > 0 || typeof id === 'string' && /^[A-Za-z0-9_-]{1,256}$/.test(id) && id !== '0'
}

function files(value: Object, key: string): SearchHealth {
  if (!Array.isArray(value)) return SearchHealth.Unknown
  if (value.length === 0) return SearchHealth.Invalid
  const first = value[0] as ProbeData
  return first && positiveId(first[key]) ? SearchHealth.Valid : SearchHealth.Unknown
}

// Only explicit provider responses can mark a share dead. A login page,
// failed password, timeout, redirect, malformed reply or rate limit cannot.
export function probeResult(provider: string, response: string): SearchHealth {
  const data = JSON.parse(response) as ProbeData
  if (!data || typeof data !== 'object' || Array.isArray(data)) return SearchHealth.Unknown
  const message = ['message', 'msg', 'errmsg', 'error_description', 'error', 'desc'].map((key: string) =>
    typeof data[key] === 'string' ? String(data[key]).slice(0, 256) : '').join(' ')
  if (data['code'] === 429 || data['code'] === '429' || String(data['code']) === '100011' ||
    /频繁|限流|too many requests|rate.?limit|frequency/i.test(message)) throw new Error('limited')
  if (/captcha|验证码|人机|风控|安全验证|登录|令牌|凭据|login|unauth|token|提取码|访问码|密码|password|pass.?code|accesscode/i.test(message)) {
    return SearchHealth.Unknown
  }
  const expired = /(?:分享(?:链接|文件|内容)?|链接)(?:已(?:经)?(?:被)?|被)?(?:不存在|取消|删除|失效|过期)|分享已关闭|share[._ ]?(?:link[._ ]?)?(?:not[._ ]?found|expired|cancelled|canceled|deleted)/i.test(message)
  if (data['success'] === false || data['error']) return SearchHealth.Unknown
  if (provider === 'baidu') {
    const code = String(data['errno'])
    if (['-9', '-12', '-62'].includes(code)) return SearchHealth.Unknown
    if (code !== '0') return expired && /^-?\d+$/.test(code) ? SearchHealth.Invalid : SearchHealth.Unknown
    return files(data['list'], 'fs_id')
  }
  if (provider === 'pan123') {
    const code = String(data['code'])
    if (code !== '0') return expired && /^-?\d+$/.test(code) ? SearchHealth.Invalid : SearchHealth.Unknown
    const record = data['data'] as ProbeData
    if (!record || flag(record['HasPwd'])) return SearchHealth.Unknown
    if (flag(record['Expired'])) return SearchHealth.Invalid
    const rows = record['InfoList'] ?? record['infoList']
    return files(Array.isArray(rows) ? rows : (rows as ProbeData)?.['list'], 'FileId')
  }
  if (provider === 'tianyi') {
    for (const field of ['res_code', 'errorCode', 'code']) {
      if (data[field] === undefined) continue
      const code = String(data[field])
      if (['ShareNotFound', 'ShareInfoNotFound', 'ShareExpired', 'ShareExpiredError', 'ShareCanceled', 'ShareAuditNotPass', 'FileNotFound'].includes(code)) {
        return SearchHealth.Invalid
      }
      if (!['0', 'Success', 'success'].includes(code)) return SearchHealth.Unknown
    }
    if (Number(data['shareType']) === 3 || (Number(data['shareType']) !== 1 && flag(data['needAccessCode']))) return SearchHealth.Unknown
    return positiveId(data['fileId']) && typeof data['fileName'] === 'string' && data['fileName'] ?
      SearchHealth.Valid : SearchHealth.Unknown
  }
  if (provider === 'xunlei') {
    const status = String(data['share_status'])
    if (['SENSITIVE_RESOURCE', 'DELETED', 'EXPIRED', 'CANCELLED', 'NOT_FOUND'].includes(status)) return SearchHealth.Invalid
    if (status === 'OK' && String(data['error_code'] ?? 0) === '0') return files(data['files'], 'id')
  }
  return SearchHealth.Unknown
}
