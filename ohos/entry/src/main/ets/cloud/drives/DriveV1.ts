// The Xunlei and PikPak web clients share the drive/v1 file contract.
import { DriveFile, contentMd5, fileKey, pikpakRevision } from '../Files'
import { publicAllowed } from '../ContentLinks'
import { shareDuration, shareName, ShareOptions, shareReceipt, wrongShareItems } from '../ShareCapabilities'
import { Adapter, Capacity, capacityOf, thumbnail, Fields, Json, Listing, RestoreRequest, checkLink, dataRows, field, query, record } from './Protocol'

const FILES = '/drive/v1/files'

function v1RestoreId(id: string): boolean {
  return /^[A-Za-z0-9_-]{1,256}$/.test(id) && !['0', 'null', 'undefined'].includes(id)
}

function v1RestoreReply(response: Json): Json {
  const data = response['data'] === undefined ? response : record(response['data'])
  for (const row of data === response ? [data] : [response, data]) {
    const status = field(row, ['share_status'])
    if (status === 'PASS_CODE_ERROR' || status === 'PASS_CODE_EMPTY') throw new Error('请核对分享提取码')
    if (status && status !== 'OK') throw new Error('分享已失效或暂不可访问')
    if (row['error'] || ['error_code', 'errorCode', 'errno', 'code'].some((key: string) =>
      row[key] !== undefined && field(row, [key]) !== '0') ||
      (row['success'] !== undefined && !['true', '1'].includes(String(row['success']))) ||
      ['restore_status', 'phase', 'status', 'state'].some((key: string) =>
        /FAIL|ERROR|CANCEL|DENIED|^false$|^[45]\d\d$/i.test(String(row[key])))) {
      throw new Error('网盘转存失败，请检查容量或分享状态')
    }
  }
  return data
}

// Xunlei's trace is a JSON string keyed by the original share IDs. Do not
// mistake a single receipt or a partial trace for a successful multi-select.
function tracedFiles(result: Json, ids: string[], destination: string): string[] {
  const message = '迅雷未确认全部转存结果，请刷新目标目录核对'
  if (result['restore_status'] !== undefined && result['restore_status'] !== 'RESTORE_COMPLETE') throw new Error(message)
  const target = (id: string): boolean => v1RestoreId(id) && id !== destination && !ids.includes(id)
  const raw = result['file_id']
  if (typeof raw === 'number' && !Number.isSafeInteger(raw)) throw new Error(message)
  const single = field(result, ['file_id'])
  const params = result['params'] === undefined ? undefined : record(result['params'])
  const trace = params?.['trace_file_ids']
  if (trace === undefined) {
    if (ids.length === 1 && target(single)) return [single]
    throw new Error(message)
  }
  // This is a flat ID map. No valid ID contains a colon, and JSON.parse
  // alone silently keeps only the last occurrence of a duplicate key.
  if (typeof trace !== 'string' || trace.length > 1024 * 1024 || trace.match(/:/g)?.length !== ids.length) {
    throw new Error(message)
  }
  let mapping: Json
  try { mapping = record(JSON.parse(trace) as Object) } catch { throw new Error(message) }
  const saved = ids.map((id: string) => {
    const value = mapping[id]
    if (typeof value === 'number' && !Number.isSafeInteger(value)) throw new Error(message)
    return field(mapping, [id])
  })
  if (Object.keys(mapping).length !== ids.length || new Set<string>(saved).size !== ids.length ||
    saved.some((id: string) => !target(id)) || (ids.length === 1 && single && single !== saved[0])) {
    throw new Error(message)
  }
  return saved
}

export class DriveV1 extends Adapter {
  private async call(method: string, path: string, body?: Json): Promise<Json> {
    const headers: Fields = {
      'Authorization': 'Bearer ' + this.login.access, 'X-Device-Id': this.login.device, 'X-Client-Id': this.login.client
    }
    if (this.login.platform === 'xunlei') headers['X-Client-Version'] = '1.93.9'
    else {
      headers['X-Sdk-Version'] = '8.1.4'
      headers['X-Protocol-Version'] = '301'
    }
    if (this.login.verification) headers['X-Captcha-Token'] = this.login.verification
    const result = await this.http.send({ method, path, headers, body: body ? JSON.stringify(body) : undefined })
    const error = result['error']
    const code = result['error_code']
    // A named challenge or authorization error must not sign out the user
    // even if the response also includes a generic numeric auth failure.
    if (error === 'unauthenticated' || this.login.platform === 'pikpak' &&
      (error === 'invalid_grant' || error === 'invalid_refresh_token' ||
        ((!error || error === 'invalid_token') && (code === 4126 || code === '4126')))) {
      throw new Error('登录已过期，请重新登录')
    }
    if (error || Number(code ?? 0) !== 0) {
      throw new Error('网盘拒绝请求，请在官网登录或完成验证')
    }
    return result
  }

  async identify(): Promise<string> {
    if (this.login.platform !== 'pikpak') return ''
    const info = await this.call('GET', '/v1/user/me')
    return field(info, ['sub'])
  }

  async capacity(): Promise<Capacity | undefined> {
    const data = record((await this.call('GET', '/drive/v1/about'))['quota'])
    return capacityOf(field(data, ['usage']), field(data, ['limit']))
  }

  async list(parent: string): Promise<DriveFile[]> {
    const result = new Listing()
    let restricted = false
    const xunlei = this.login.platform === 'xunlei'
    let cursor = ''
    do {
      const params: Fields = { 'parent_id': parent === '0' ? '' : parent, 'page_token': cursor,
        'limit': xunlei ? '100' : '500', 'with_audit': String(xunlei), 'filters': '{"trashed":{"eq":false}}' }
      params['thumbnail_size'] = xunlei ? 'SIZE_LARGE' : 'SIZE_SMALL'
      const response = await this.call('GET', FILES + '?' + query(params))
      if (!publicAllowed(response)) restricted = true
      for (const row of dataRows(response['files'])) {
        const kind = field(row, ['kind'])
        if (kind !== 'drive#file' && kind !== 'drive#folder') throw new Error('无法确认项目类型')
        if (row['trashed'] === true) continue
        const container = row['parent_id']
        if (container !== undefined && (typeof container !== 'string' && container !== 0 ||
          (String(container) || '0') !== (parent || '0'))) throw new Error('文件所在目录已变化，请刷新')
        result.add(field(row, ['id']), field(row, ['name']), kind === 'drive#folder',
          field(row, ['size']), field(row, ['modified_time', 'updated_time', 'created_time']), thumbnail(this.login.platform, row))
        if (!publicAllowed(row)) result.files[result.files.length - 1].downloadBlocked = true
        if (xunlei && kind === 'drive#file') {
          let digest = ''
          for (const key of ['hash', 'hashes']) {
            const hashes = row[key]
            if (!hashes || typeof hashes !== 'object' || Array.isArray(hashes)) continue
            const raw = (hashes as Json)['md5']
            if (raw === undefined) continue
            const value = contentMd5(raw as string)
            if (!value || digest && digest !== value) { digest = ''; break }
            digest = value
          }
          if (digest) result.files[result.files.length - 1].md5 = digest
        } else if (this.login.platform === 'pikpak' && kind === 'drive#file') {
          const revision = pikpakRevision(row['hash'])
          if (revision) result.files[result.files.length - 1].contentRevision = revision
        }
      }
      cursor = field(response, ['next_page_token'])
      if (cursor) result.next(cursor)
    } while (cursor)
    if (restricted) result.files.forEach((file: DriveFile) => { file.downloadBlocked = true })
    return result.files
  }

  async share(items: DriveFile[], pass: string, days: number, options?: ShareOptions): Promise<string> {
    const ids = this.shareSelection(items, pass, days, options)
    const platform = this.login.platform
    const period = shareDuration(platform, days)
    const open = options?.access === 'public'
    let body: Json
    if (platform === 'xunlei') {
      const params: Json = { 'subscribe_push': 'false', 'WithPassCodeInLink': 'true',
        'with_pass_code_in_link': 'true' }
      if (pass) params['pass_code'] = pass
      body = { 'file_ids': ids, 'share_to': 'copy', 'params': params, 'title': shareName(items, options?.title),
        'restore_limit': '-1', 'expiration_days': String(period) }
    } else if (platform === 'pikpak') {
      body = { 'file_ids': ids, 'expiration_days': period, 'share_to': open ? 'publiclink' : 'encryptedlink',
        'pass_code_option': open ? 'NOT_REQUIRED' : 'REQUIRED' }
      if (pass) body['custom_pass_code'] = pass
    } else throw new Error('此网盘不支持创建分享')
    const result = await this.call('POST', '/drive/v1/share', body)
    return shareReceipt(platform, pass, days, {
      url: field(result, ['share_url']), id: field(result, ['share_id']), password: result['pass_code'],
      period: result['expiration_days'], invalid: result['success'] === false ||
        (result['share_to'] !== undefined && result['share_to'] !== body['share_to']) ||
        (result['pass_code_option'] !== undefined && result['pass_code_option'] !== (open ? 'NOT_REQUIRED' : 'REQUIRED')) ||
        wrongShareItems(ids, result['file_ids'])
    }, options)
  }

  private async waitForRestore(task: string): Promise<void> {
    if (!v1RestoreId(task)) throw new Error('PikPak 未返回有效转存任务，请刷新目标目录核对')
    for (let attempt = 0; attempt < 60; attempt++) {
      if (attempt) await new Promise<void>((resolve) => setTimeout(resolve, 1000))
      const result = v1RestoreReply(await this.call('GET', '/drive/v1/tasks/' + task))
      for (const key of ['id', 'task_id', 'restore_task_id']) {
        if (result[key] !== undefined && field(result, [key]) !== task) throw new Error('PikPak 转存任务不匹配')
      }
      const phase = field(result, ['phase'])
      if (phase === 'PHASE_TYPE_COMPLETE') return
      if (!['PHASE_TYPE_PENDING', 'PHASE_TYPE_RUNNING', 'PHASE_TYPE_WAITING', 'PHASE_TYPE_QUEUED'].includes(phase)) {
        throw new Error('PikPak 未确认转存结果，请刷新目标目录核对')
      }
    }
    throw new Error('PikPak 仍在处理转存，请稍后刷新，勿重复提交')
  }

  async restore(request: RestoreRequest, destination: string): Promise<string[]> {
    const pikpak = this.login.platform === 'pikpak'
    const share = request.shareId
    const token = request.token
    const ids = request.items.map((file: DriveFile) => file.id)
    const ancestors = pikpak ? request.ancestors.slice() : []
    const parent = destination === '0' ? '' : destination
    if ((!pikpak && this.login.platform !== 'xunlei') || !this.login.access || this.login.cookie ||
      request.platform !== this.login.platform || !v1RestoreId(share) || (!token && (pikpak || !!request.code)) ||
      token === this.login.access || token.length > 8192 || /[\x00-\x20\x7f]/.test(token) ||
      (destination !== '0' && !v1RestoreId(destination)) ||
      request.items.some((file: DriveFile) => !!file.restoreBlocked || !!file.space || !!file.readOnly ||
        !!file.spaceId && file.spaceId !== '0') ||
      !ids.length || new Set<string>(ids).size !== ids.length || ids.some((id: string) => !v1RestoreId(id)) ||
      ancestors.some((id: string) => !v1RestoreId(id) || ids.includes(id)) ||
      new Set<string>(ancestors).size !== ancestors.length ||
      (pikpak && (ancestors[ancestors.length - 1] ?? '0') !== (request.parent || '0'))) {
      throw new Error('分享目录或登录状态已变化，请重新打开分享')
    }
    // The public layer re-lists a single directory. All items therefore
    // share the same ancestry. Only PikPak needs batches and a task poll.
    const size = pikpak ? 100 : ids.length
    for (let start = 0; start < ids.length; start += size) {
      const result = v1RestoreReply(await this.call('POST', '/drive/v1/share/restore', {
        'share_id': share, 'pass_code_token': token, 'file_ids': ids.slice(start, start + size),
        'ancestor_ids': ancestors, 'parent_id': parent, 'specify_parent_id': true
      }))
      if (!pikpak) return tracedFiles(result, ids, destination)
      await this.waitForRestore(field(result, ['restore_task_id']))
    }
    return []
  }

  async writeName(parent: string, name: string, target?: DriveFile, created?: (id: string) => void): Promise<void> {
    if (target) {
      await this.call('PATCH', FILES + '/' + encodeURIComponent(target.id), { 'name': name })
      return
    }
    const body: Json = { 'kind': 'drive#folder', 'name': name, 'parent_id': parent === '0' ? '' : parent }
    if (this.login.platform === 'xunlei') body['space'] = ''
    const result = await this.call('POST', FILES, body)
    const folder = result['file'] ? record(result['file']) : result
    if (!field(folder, ['id']) || folder['kind'] && folder['kind'] !== 'drive#folder') {
      throw new Error('创建结果未确认，请刷新目录')
    }
    created?.(field(folder, ['id']))
  }

  async change(items: DriveFile[], destination?: string): Promise<void> {
    const xunlei = this.login.platform === 'xunlei'
    const body: Json = { 'ids': items.map((item: DriveFile) => item.id) }
    if (xunlei) body['space'] = ''
    if (destination) {
      const target: Json = { 'parent_id': destination === '0' ? '' : destination }
      if (xunlei) target['space'] = ''
      body['to'] = target
    }
    const expected = xunlei && destination ? items.map(fileKey) : []
    const receipt = await this.call('POST', FILES + (destination ? ':batchMove' : ':batchTrash'), body)
    if (!xunlei || !destination) return
    if (receipt['success'] === false) throw new Error('迅雷拒绝移动，请核对文件和目标目录')
    // Acceptance is asynchronous. Confirm a single target snapshot, never
    // replay the write or combine hits from different poll attempts.
    for (let attempt = 0; attempt < 8; attempt++) {
      if (attempt) await new Promise<void>((resolve) => setTimeout(resolve, 750))
      const found = new Set<string>((await this.list(destination)).map(fileKey))
      if (expected.every((key: string) => found.has(key))) return
    }
    throw new Error('迅雷已受理移动，列表尚未更新，请稍后刷新确认')
  }

  async direct(item: DriveFile): Promise<string> {
    if (!item.id || item.folder || item.space || item.downloadBlocked) throw new Error('请选择可下载的文件')
    const params = this.login.platform === 'xunlei' ?
      '_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE&with=hdr10&with=subtitle_files&with=task&with=public_share_tag' :
      'thumbnail_size=SIZE_SMALL'
    const data = await this.call('GET', FILES + '/' + encodeURIComponent(item.id) + '?' + params)
    if (!publicAllowed(data) || data['success'] === false || data['trashed'] === true) throw new Error('网盘不允许下载此文件')
    if ((data['id'] !== undefined && field(data, ['id']) !== item.id) ||
      (data['kind'] !== undefined && data['kind'] !== 'drive#file') ||
      (this.login.platform === 'pikpak' && item.contentRevision && data['hash'] !== undefined &&
        pikpakRevision(data['hash']) !== item.contentRevision) ||
      (item.bytes > 0 && data['size'] !== undefined && field(data, ['size']) !== String(item.bytes))) {
      throw new Error('文件已发生变化，请刷新后再下载')
    }
    const links = data['links'] ? record(data['links']) : undefined
    const download = links && links['application/octet-stream'] ? record(links['application/octet-stream']) : undefined
    if (download && !publicAllowed(download)) throw new Error('网盘不允许下载此文件')
    if (this.login.platform === 'pikpak' && item.contentRevision && download && download['hash'] !== undefined &&
      pikpakRevision(download['hash']) !== item.contentRevision) throw new Error('文件已发生变化，请刷新后再下载')
    return checkLink((download ? field(download, ['url']) : '') || field(data, ['web_content_link']))
  }

  downloadHeaders(_url: string): Fields {
    // These are the upstream download profiles. No web account fields or
    // device verification headers accompany the resulting CDN request.
    return { 'User-Agent': this.login.platform === 'pikpak' ? 'ANDROID-com.pikcloud.pikpak/1.21.0' :
      'ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 deviceName/Xiaomi_M2004j7ac ' +
      'deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 platformVersion/10 sdkVersion/512000 ' +
      'Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)' }
  }
}
