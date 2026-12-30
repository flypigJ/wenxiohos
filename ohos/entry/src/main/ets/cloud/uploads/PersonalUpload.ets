// One selected, verified file at a time. Only the queue can open grants.
import { MAX_COPY_SELECTION, UploadFile, RapidFile } from './UploadFile'
import { contentMd5 } from '../Files'
import { DriveUpload } from './DriveUpload'
import { TianyiUpload } from './TianyiUpload'
import { UploadSession } from './UploadSession'
import { uploadBaidu } from './BaiduUpload'
import { QuarkUpload } from './QuarkUpload'
import { uploadAliyun, uploadPan123, uploadMobile, rapidPan123 } from './TokenUpload'
import { uploadCT, uploadLanzou, upload115 } from './WebUpload'

export function uploadError(reason: string, submitted: boolean): string {
  if (reason === 'login') return '登录已过期，请重新登录网盘'
  if (reason === 'reserved') return '目录里仍有上次上传的项目，请核对并处理后重试'
  if (reason === 'duplicate' || reason === 'conflict') return '当前目录已有同名文件或文件夹，请重命名后重试'
  if (reason === 'verification') return '网盘要求验证，请在官网登录后重试'
  if (reason === 'flow') return '天翼今日流量额度已用尽，请明天再试'
  if (reason === 'rate-limit') return '网盘请求过于频繁，请稍后重试'
  if (reason === 'quota') return '网盘剩余空间不足'
  if (reason === 'account') return '登录状态已变更，请重新进入网盘核对'
  if (submitted || reason === 'receipt' || reason === 'pending') return '上传结果未确认，请先刷新网盘目录核对'
  if (reason === 'copy-space') return '本机可用空间不足，请清理后重试'
  if (reason === 'copy-changed') return '来源文件已变化或失效，请重新选择'
  if (reason === 'copy-login') return '请登录来源网盘后重新打开分享'
  if (reason === 'copy-denied') return '来源分享不允许复制此项目'
  if (reason === 'copy-save-first') return '请先转存到个人网盘再复制'
  if (reason === 'copy-reply') return '无法确认来源网盘返回的是原文件'
  if (reason === 'copy-network') return '读取来源文件失败，请检查网络后重试'
  if (reason === 'copy-wifi') return '请连接 Wi-Fi 后重试复制'
  if (reason === 'copy-cleanup') return '复制缓存清理失败，请核对目标目录'
  if (reason === 'copy-limit') return '一次最多复制 ' + MAX_COPY_SELECTION + ' 项'
  if (reason === 'stopped') return '复制已停止'
  if (reason === 'cancel') return '已取消上传'
  if (reason === 'background') return '应用已切至后台，上传已停止'
  if (reason === 'space') return '请先进入有写入权限的网盘空间'
  if (reason === 'unsupported') return '此文件需要网盘其他上传方式，请在官网上传'
  if (reason === 'name') return '文件名无效，请重命名后重试'
  if (reason === 'replaced') return '文件或目标目录已变化，请核对后重新选择'
  if (reason === 'tree') return '文件夹过大或层级过深，请分批选择'
  if (reason === 'grant') return '无法访问所选文件，请重新选择'
  if (reason === 'repeat') return '已加入上传队列，请勿重复添加'
  if (reason === 'capability') return '此设备不支持选择文件夹'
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

export function pickedUri(value: string): boolean {
  if (!/^file:\/\/(?:docs|media)\/[^?#\\\x00-\x1f\x7f]+$/.test(value)) return false
  for (const segment of value.slice(value.indexOf('/', 7) + 1).split('/')) {
    const part = decodeURIComponent(segment)
    if (!part || part === '.' || part === '..' || /[\x00-\x1f\x7f\\\/]/.test(part)) return false
  }
  return true
}

export function supportsRapid(platform: string): boolean {
  return ['pan123', 'tianyi', 'guangya'].includes(platform)
}

export async function reuseOriginal(session: UploadSession, file: RapidFile): Promise<string> {
  if (!contentMd5(file.md5) || !supportsRapid(session.platform)) throw new Error('copy-reply')
  if (session.submitted) throw new Error('pending')
  await session.vacantName(file.name)
  await session.checkAccount()
  let id: string | undefined
  if (session.platform === 'pan123') id = await rapidPan123(session, file)
  else if (session.platform === 'tianyi' && session.remote instanceof TianyiUpload) {
    id = await session.remote.rapid(file, session)
  } else if (session.platform === 'guangya' && session.remote instanceof DriveUpload) {
    id = await session.remote.rapid(file, session)
  } else throw new Error('unsupported')
  session.check()
  if (id === undefined) {
    if (session.submitted) throw new Error('pending')
    return ''
  }
  // A positive response is already a write. Never replay it on uncertain
  // listing results, including loss of the network or an account switch.
  session.submitted = true
  return session.confirmRapid(file, id)
}

export async function sendFile(session: UploadSession, file: UploadFile, cookie: string): Promise<string> {
  file.checking()
  await session.vacant(file)
  const start = Date.now()
  let id = ''
  if (session.remote) {
    id = await session.remote.upload(file, session)
  } else if (session.platform === 'pan115') {
    id = await upload115(session, file)
  } else if (session.platform === 'c139') {
    id = await uploadMobile(session, file)
  } else if (session.platform === 'ctfile') {
    id = await uploadCT(session, file)
  } else if (session.platform === 'lanzou') {
    id = await uploadLanzou(session, file)
  } else if (session.platform === 'aliyun') {
    id = await uploadAliyun(session, file)
  } else if (['baidu', 'quark', 'uc', 'pan123'].includes(session.platform)) {
    const sums = await file.hashes(session.platform === 'baidu', session.platform === 'pan123')
    if (Date.now() - start > 1000) await session.vacant(file)
    switch (session.platform) {
      case 'pan123': id = await uploadPan123(session, file, sums.md5); break
      case 'baidu': id = await uploadBaidu(session, file, sums, cookie); break
      case 'uc':
      case 'quark': id = await new QuarkUpload(session).upload(file, sums); break
      default: throw new Error('unsupported')
    }
  } else throw new Error('unsupported')
  return session.confirm(file, id)
}
