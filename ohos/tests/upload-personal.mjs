// Native picker, file descriptors, account binding, directory reads and every
// RCP exchange are in-memory fixtures. No file grants or network are used.
import { emptyCopyRecovery } from './support/drive.mjs'
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const modules = ['media/MediaFormat.ts', 'cloud/AccountCookies.ets', 'cloud/uploads/UploadParts.ts',
  ...['UploadFile', 'UploadSession', 'BaiduUpload', 'QuarkUpload', 'PersonalUpload', 'UploadSelection', 'UploadTask', 'UploadQueue']
    .map(name => 'cloud/uploads/' + name + '.ets')]
const code = modules.map(path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8'))
  .join('\n').replace(/^(?:import .+|export \{.+\})$/gm, '').replace(/^export /gm, '')
const load = new Function('fs', 'hash', 'util', 'picker', 'AccountStore', 'accountCookie', 'Personal', 'rcp', 'netdiskAgent',
  'deviceInfo', 'canIUse', 'fileUri', 'CopyRecovery', 'setTimeout',
  stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn { pcsOrigin, ossOrigin, UploadQueue, UploadSession }')
const md5 = data => createHash('md5').update(data).digest('hex')
const quarkCookie = '__pus=fixture; __puus=fixture2'
const baiduCookie = 'BDUSS=fixture; STOKEN=fixture2'
const src = Buffer.from('fixture file')
const blockSize = 4194304

function fixture(platform = 'quark', bytes = src) {
  const cookie = platform === 'baidu' ? baiduCookie : quarkCookie
  const state = {
    picker: ['file://docs/storage/Users/currentUser/abc.txt'], opened: 0, closed: 0, reads: 0, active: true,
    cookie, calls: [], uploads: [], lists: 0, progress: [], saved: false, name: 'abc.txt', content: bytes,
    stat: { isFile: () => true, isDirectory: () => false, isSymbolicLink: () => false,
      location: 1, size: bytes.length, mtime: 1700000000, mtimeNs: 2n, ino: 3n },
    before: [], after: [{ id: 'id1', name: 'abc.txt', bytes: bytes.length, folder: false, grant: '9223372036854775807' }],
    directory: '0', sessionCloses: 0, cancels: 0, handle: undefined
  }
  const fs = {
    OpenMode: { READ_ONLY: 0, NOFOLLOW: 1, NONBLOCK: 2, DIR: 4 },
    async open(path, mode) {
      state.opened++
      state.openedAs = [path, mode]
      return { name: state.name, fd: 77 }
    },
    async close() { state.closed++ },
    async stat() { return { ...state.stat } },
    async read(fd, data, { offset, length }) {
      state.reads++
      const amount = Math.min(length, state.fragment || length)
      new Uint8Array(data).set(state.content.subarray(offset, offset + amount))
      return amount
    }
  }
  const picker = {
    DocumentSelectMode: { FOLDER: 1 },
    DocumentSelectOptions: class {},
    DocumentViewPicker: class {
      async select(options) {
        state.options = options
        state.onPick?.()
        return state.picker
      }
    }
  }
  const app = {
    on(event, handle) { state.handle = handle },
    off(_event, handle) { if (state.handle === handle) state.handle = undefined }
  }
  const accountStore = { ownerId: () => state.accountId ?? 'account-1', watching: () => () => state.active }
  class Personal {
    constructor(id, login, pin) { state.owner = [id, login, pin] }
    async verifyDestination(parent, id) {
      state.probes=(state.probes||0)+1
      const folder=state.remote?.get(parent.slice(0,parent.lastIndexOf('/'))||'0')?.find(e=>e.id===parent&&e.folder)
      if (!id || id !== (folder?.grant ?? state.folderId)) throw new Error('目标文件夹已变化')
    }
    async list(parent) {
      state.lists++
      state.listed = parent
      if (state.remote) return state.remote.get(parent) || []
      if (state.saved && state.readback) return state.readback()
      return state.saved ? state.after : state.before
    }
    async writeName(parent, name) { state.createFolder(parent, name) }
    close() { state.ownerClosed = true }
  }
  const util = {
    TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text) } },
    TextDecoder: { create: () => ({ decodeToString: value => new TextDecoder().decode(value) }) },
    Base64Helper: class { encodeToStringSync(data) { return Buffer.from(data).toString('base64') } },
    generateRandomUUID: () => 'b482fdac-51f2-4260-8177-26909981f139'
  }
  const hash = {
    createHash(name) {
      const digest = createHash(name)
      return { update: data => digest.update(Buffer.from(data)), digest: () => digest.digest('hex').toUpperCase() }
    }
  }
  const rcp = {
    Request: class {
      constructor(url, method, headers, body) {
        Object.assign(this, { url: new URL(url), method, headers: { ...headers }, body })
      }
    },
    MultipartForm: class { constructor(fields) { this.fields = fields } },
    createSession({ requestConfiguration }) {
      return {
        async fetch(req) {
          state.calls.push(req)
          req.redirect = requestConfiguration.transfer.autoRedirect
          const data = req.body?.fields?.file?.contentOrPath?.content || (req.method === 'PUT' && req.body)
          if (data) {
            state.uploads.push(Buffer.from(data))
            requestConfiguration.tracing.httpEventsHandler.onUploadProgress(data.byteLength, data.byteLength / 2)
          }
          const response = await state.respond(req)
          const text = typeof response.body === 'string' ? response.body : JSON.stringify(response.body ?? {})
          const body = new TextEncoder().encode(text)
          req.destination(body.slice(0, 8).buffer)
          req.destination(body.slice(8).buffer)
          return { statusCode: response.statusCode || 200, headers: response.headers || {} }
        },
        cancel() { state.cancels++; state.cancelRequest?.() },
        close() { state.sessionCloses++ }
      }
    }
  }
  state.fs = fs
  state.device = { sdkApiVersion: 26 }
  state.api = load(fs, hash, util, picker, accountStore, async () => state.cookie, Personal, rcp, 'app',
    state.device, () => true, { FileUri: class { isRemoteUri() { return false } } }, emptyCopyRecovery,
    (fn, ms) => state.timer ? state.timer(fn, ms) : setTimeout(fn, ms))
  state.context = { getApplicationContext: () => app }
  const queue = state.api.UploadQueue
  state.queue = queue
  state.pause = () => queue.pause(queue.rows()[0].id)
  state.run = async () => {
    const detach = queue.watch(([row]) => {
      if (!row?.active || !/^(检查文件|正在上传|正在确认)/.test(row.phase)) return
      const progress = { ...row, phase: row.phase.split(' ')[0] }
      state.progress.push(progress)
      state.onProgress?.(progress)
    })
    try {
      if (!await queue.pick(state.context, platform, state.directory, false, state.folderId)) return ''
      const [row] = await settled(state)
      state.result = row
      if (!row.finished) throw new Error(row.error || row.phase)
      return row.name
    } finally {
      detach()
      for (const row of queue.rows()) queue.remove(row.id)
      state.handle?.onApplicationForeground()
    }
  }
  return state
}

function quark(platform = 'quark') {
  const state = fixture(platform)
  state.pre = {
    task_id: 'task', upload_url: 'https://oss-cn-hangzhou.aliyuncs.com/', bucket: 'disk-test',
    upload_id: 'upload', obj_key: 'test/object', auth_info: 'info', callback: { callbackUrl: 'https://pan.quark.cn/callback' }
  }
  state.respond = req => {
    const path = req.url.pathname
    if (path.endsWith('/upload/pre')) return {
      body: { status: 200, metadata: { part_size: 5 }, data: state.pre },
      headers: { date: 'Sun, 01 Sep 2024 12:00:00 GMT' }
    }
    if (path.endsWith('/update/hash')) {
      if (state.rapid) state.saved = true
      return { body: { status: 200, data: { finish: !!state.rapid } } }
    }
    if (path.endsWith('/upload/auth')) return { body: { code: 0, data: { auth_key: 'OSS ephemeral' } } }
    if (req.method === 'PUT') return { headers: { ETag: ['"' + md5(Buffer.from(req.body)) + '"'] }, body: '' }
    if (path.endsWith('/upload/finish')) {
      state.saved = true
      return { body: { status: 200, data: { fid: 'id1' } } }
    }
    return { body: '<CompleteMultipartUploadResult/>' }
  }
  return state
}

function baidu(content = src) {
  const state = fixture('baidu', content)
  state.server = 'https://up-test.pcs.baidu.com/'
  state.needed = [0]
  state.respond = req => {
    if (req.url.pathname.endsWith('/precreate')) {
      if (state.rapid) {
        state.saved = true
        return { body: { errno: 0, return_type: 2, info: { fs_id: state.after[0].grant, ...state.receipt } } }
      }
      return { body: { errno: 0, return_type: 1, uploadid: 'upload-id', block_list: state.needed } }
    }
    if (req.url.searchParams.get('method') === 'locateupload') {
      return { body: { servers: [{ server: state.server }] } }
    }
    if (req.url.pathname.endsWith('/superfile2')) {
      return { body: { md5: state.badHash ? '0'.repeat(32) : md5(state.uploads.at(-1)) } }
    }
    if (req.url.pathname.endsWith('/create')) {
      state.saved = true
      return { body: '{"errno":0,"fs_id":9223372036854775807}' }
    }
    return { statusCode: 400 }
  }
  return state
}

function released(state) {
  assert.equal(state.opened, state.closed)
  assert.equal(state.handle, undefined)
  assert.equal(state.sessionCloses, state.calls.length)
  assert.ok(state.calls.every(req => req.redirect === false))
}

test('An empty picker, stale login, unsafe URI or unsupported parent never opens a local file', async () => {
  const empty = fixture()
  empty.picker = []
  assert.equal(await empty.run(), '')
  assert.equal(empty.options.maxSelectNumber, 500)
  assert.equal(empty.opened, 0)
  assert.equal(empty.lists, 0)
  released(empty)
  for (const key of ['https://invalid/object', 'file:///tmp/file', 'file://docs/../a', 'file://docs/a%2Fb',
    'file://docs/abc?x=1', 'file://docs/%00']) {
    const s = fixture()
    s.picker = [key]
    await assert.rejects(s.run(), /本机/)
    assert.equal(s.opened, 0)
    released(s)
  }
  for (const key of ['abc/..', '/test//x', '/test/../x', '/a/%2e%2e']) {
    const s = baidu()
    s.directory = key
    await assert.rejects(s.run(), /个人网盘/)
    assert.equal(s.opened, 0)
  }
  const stale = fixture()
  stale.onPick = () => { stale.cookie = '__pus=other; __puus=other' }
  await assert.rejects(stale.run(), /登录状态/)
  assert.equal(stale.opened, 0)
  assert.equal(stale.calls.length, 0)
  released(stale)
})

test('Directories, remote-only files, empty files, unsafe or duplicate names cannot start an upload', async () => {
  for (const change of [{ isFile: () => false }, { location: 2 }, { location: 0 }, { size: 0 }]) {
    const s = fixture()
    Object.assign(s.stat, change)
    await assert.rejects(s.run(), /本机|空文件/)
    assert.equal(s.reads, 0)
    released(s)
  }
  const unsafe = fixture()
  unsafe.name = 'a/../b'
  await assert.rejects(unsafe.run(), /文件名/)
  const duplicate = fixture()
  duplicate.before = [{ name: 'ABC.txt', folder: true, id: 'existing' }]
  await assert.rejects(duplicate.run(), /同名/)
  assert.equal(duplicate.reads, 0)
  assert.equal(duplicate.calls.length, 0)
  released(duplicate)
})

for (const platform of ['quark', 'uc']) {
  test(platform + ' sends exact signed parts, merges once and verifies the current parent', async () => {
    const s = quark(platform)
    if (platform === 'uc') s.stat.location = 3
    s.fragment = 3
    s.directory = 'parent-id'
    assert.equal(await s.run(), 'abc.txt')
    assert.equal(s.listed, s.directory)
    assert.deepEqual(s.owner, [platform, undefined, quarkCookie])
    assert.deepEqual(s.openedAs, [s.picker[0], s.fs.OpenMode.NOFOLLOW | s.fs.OpenMode.NONBLOCK])
    const first = JSON.parse(s.calls[0].body)
    assert.equal(first.pdir_fid, s.directory)
    assert.equal(first.same_path_reuse, false)
    const second = JSON.parse(s.calls[1].body)
    assert.equal(second.md5, md5(src))
    assert.equal(second.sha1, createHash('sha1').update(src).digest('hex'))
    assert.deepEqual(Buffer.concat(s.uploads), src)
    assert.equal(s.uploads.length, 3)
    const oss = s.calls.filter(c => c.url.hostname.endsWith('.aliyuncs.com'))
    const api = s.calls.filter(c => !oss.includes(c))
    assert.ok(api.every(c => c.headers.Cookie === quarkCookie &&
      c.url.hostname === (platform === 'quark' ? 'drive-pc.quark.cn' : 'pc-api.uc.cn')))
    assert.ok(oss.every(c => c.headers.Cookie === undefined && c.headers.Authorization === 'OSS ephemeral'))
    const auth = api.filter(c => c.url.pathname.endsWith('/upload/auth')).map(c => JSON.parse(c.body))
    assert.equal(auth.length, 4)
    assert.ok(auth[0].auth_meta.includes(oss[0].headers['x-oss-date']))
    assert.ok(auth[0].auth_meta.endsWith('/disk-test/test/object?partNumber=1&uploadId=upload'))
    const merged = oss.at(-1)
    assert.equal(merged.method, 'POST')
    assert.equal(merged.headers['Content-MD5'], createHash('md5').update(merged.body).digest('base64'))
    assert.equal((merged.body.match(/<PartNumber>/g) || []).length, 3)
    assert.deepEqual([...new Set(s.progress.map(p => p.phase))], ['检查文件', '正在上传', '正在确认'])
    assert.equal(s.progress.at(-1).done, src.length)
    assert.equal(s.lists, 3)
    released(s)
  })
}

test('Quark retries only the rejected part with a new authorization and merges out-of-order replies by number', async () => {
  const s = quark(), normal = s.respond, waits = [], finished = []
  s.timer = (fn, delay) => {waits.push(delay); fn()}
  s.respond = async req => {
    if (req.method === 'PUT') {
      const index = Number(req.url.searchParams.get('partNumber'))
      if (index === 1 && !waits.length) {
        await new Promise(resolve => setImmediate(resolve))
        return {statusCode: 503, body: 'Service Unavailable', headers: {'Retry-After': ['4']}}
      }
      finished.push(index)
    }
    return normal(req)
  }
  assert.equal(await s.run(), 'abc.txt')
  assert.deepEqual(waits, [4000])
  assert.deepEqual(finished, [2, 3, 1])
  const puts = s.calls.filter(req => req.method === 'PUT')
  assert.equal(puts.length, 4)
  assert.equal(puts[0].body, puts[3].body)
  assert.equal(puts[0].url.href, puts[3].url.href)
  assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/upload/auth')).length, 5)
  const commits = s.calls.filter(req => req.method === 'POST' && req.url.hostname.endsWith('.aliyuncs.com'))
  assert.equal(commits.length, 1)
  assert.deepEqual([...commits[0].body.matchAll(/<PartNumber>(\d+)<\/PartNumber>/g)].map(m => m[1]), ['1','2','3'])
  assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/upload/finish')).length, 1)
  released(s)
})

test('Quark holds a sibling that was awaiting its grant when a part is throttled, then checks ownership again', async () => {
  for (const mode of ['ok','account','cancel']) {
    const s = quark(), normal = s.respond
    let release, before, timers = 0
    const granted = new Promise(resolve => {release = resolve})
    s.timer = (fn, ms) => {
      assert.equal(ms, 3000)
      timers++
      release()
      setImmediate(() => {
        before = s.uploads.length
        if (mode === 'account') s.active = false
        if (mode === 'cancel') s.handle.onApplicationBackground()
        fn()
      })
    }
    s.respond = async req => {
      if (req.url.pathname.endsWith('/upload/auth') && /partNumber=[23]/.test(req.body)) await granted
      if (req.method === 'PUT' && s.uploads.length === 1) {
        return {statusCode: 429, headers: {'Retry-After': '3'}, body: ''}
      }
      return normal(req)
    }
    if (mode === 'ok') assert.equal(await s.run(), 'abc.txt')
    else await assert.rejects(s.run(), /已暂停|登录状态/)
    assert.equal(before, 1)
    assert.equal(timers, 1)
    assert.equal(s.uploads.length, mode === 'ok' ? 4 : 1)
    assert.equal(s.saved, mode === 'ok')
    released(s)
  }
})

test('Baidu repeats one temporary block only after explicit throttling delay, never a commit or an uncertain payload', async () => {
  for (const mode of ['throttle', 'dns', 'header', 'conflict', 'denied', 'challenge', 'lost', 'commit']) {
    const s = baidu(), normal = s.respond, waits = []
    s.timer = (fn, delay) => {waits.push(delay); fn()}
    s.respond = req => {
      if (mode === 'commit' && req.url.pathname.endsWith('/create')) return {statusCode: 503, body: ''}
      if (!req.url.pathname.endsWith('/superfile2') || s.uploads.length > 1) return normal(req)
      if (mode === 'dns') throw Object.assign(Error('unavailable'), {code: 1007900006})
      if (mode === 'lost') throw Object.assign(Error('interrupted'), {code: 1007900056})
      if (mode === 'header') return {statusCode: 429, body: ''}
      if (mode === 'denied') return {statusCode: 403, headers: {'Retry-After': '1'}, body: 'ExpiredToken'}
      if (mode === 'challenge') return {statusCode: 503, body: '{"code":401}'}
      if (mode === 'conflict') return {statusCode: 429, headers: {'Retry-After': '1', 'retry-after': '8'}, body: ''}
      if (mode === 'throttle') return {statusCode: 429, headers: {'Retry-After': '2'}, body: 'Too Many Requests'}
      return normal(req)
    }
    const retry = mode === 'throttle' || mode === 'dns'
    if (retry) assert.equal(await s.run(), 'abc.txt')
    else await assert.rejects(s.run())
    assert.deepEqual(waits, retry ? [mode === 'throttle' ? 2000 : 1000] : [])
    assert.equal(s.uploads.length, retry ? 2 : 1)
    if (retry) {
      assert.deepEqual(s.uploads[0], s.uploads[1])
      const blocks = s.calls.filter(req => req.url.pathname.endsWith('/superfile2'))
      assert.equal(blocks[0].url.href, blocks[1].url.href)
      assert.notEqual(blocks[0].body, blocks[1].body)
    }
    assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/precreate')).length, 1)
    assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/create')).length, Number(retry || mode === 'commit'))
    released(s)
  }
})

test('late directory visibility and connection failures share eight reads after one submission', async () => {
  for (const visible of [5,6,7,8,9]) {
    let count = 0
    const s = baidu(), delays = []
    s.timer = (fn, ms) => {delays.push(ms); fn()}
    s.readback = () => {
      if (++count === 2) throw Object.assign(Error('connect'), {code: 1007900007})
      return count >= visible ? s.after : []
    }
    if (visible <= 8) assert.equal(await s.run(), 'abc.txt')
    else {
      await assert.rejects(s.run(), /未确认/)
      assert.ok(s.result.uncertain)
    }
    assert.equal(count, Math.min(visible, 8))
    assert.deepEqual(delays, Array(count - 1).fill(750))
    assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/create')).length, 1)
    assert.equal(s.uploads.length, 1)
    released(s)
  }
})

test('authorization, account, quota and ambiguous listing errors stop confirmation at once', async () => {
  for (const error of ['请求过于频繁', '登录已过期', '网盘拒绝访问', 'unknown', 'wrong-id', 'account']) {
    let reads = 0
    const s = baidu()
    s.timer = (fn, ms) => {assert.fail('unexpected readback delay ' + ms)}
    s.readback = () => {
      reads++
      if (error === 'wrong-id') return [{...s.after[0], grant: '2'}]
      if (error === 'account') {s.active = false; return []}
      throw Error(error)
    }
    await assert.rejects(s.run())
    assert.equal(reads, 1)
    assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/create')).length, 1)
    released(s)
  }
})

test('Baidu hashes the whole file, slice and blocks, sends only the requested part and preserves 64-bit file IDs', async () => {
  const bytes = Buffer.concat([Buffer.alloc(blockSize, 18), Buffer.from('tail')])
  const s = baidu(bytes)
  s.directory = '/中文 & images'
  s.folderId = '9012894356337776001'
  s.needed = [1]
  assert.equal(await s.run(), 'abc.txt')
  const [pre, locate, send, create] = s.calls
  assert.deepEqual(s.uploads, [Buffer.from('tail')])
  assert.equal(send.url.searchParams.get('partseq'), '1')
  assert.equal(send.body.fields.file.remoteFileName, 'abc.txt')
  assert.equal(locate.url.hostname, 'd.pcs.baidu.com')
  assert.equal(send.url.hostname, 'up-test.pcs.baidu.com')
  assert.ok(s.calls.every(c => c.headers.Cookie === baiduCookie))
  const form = new URLSearchParams(pre.body)
  assert.equal(form.get('content-md5'), md5(bytes))
  assert.equal(form.get('slice-md5'), md5(bytes.subarray(0, 256 * 1024)))
  assert.deepEqual(JSON.parse(form.get('block_list')), [md5(bytes.subarray(0, blockSize)), md5(bytes.subarray(blockSize))])
  for (const request of [pre, create]) {
    const data = new URLSearchParams(request.body)
    assert.equal(data.get('path'), '/中文 & images/abc.txt')
    assert.equal(data.get('rtype'), '0')
  }
  released(s)
})

test('Rapid-save replies still require a matching directory entry and never upload file contents', async () => {
  for (const s of [baidu(), quark()]) {
    s.rapid = true
    assert.equal(await s.run(), 'abc.txt')
    assert.equal(s.uploads.length, 0)
    assert.ok(s.calls.length <= 2)
    assert.equal(s.lists, 2)
    released(s)
  }
  const mismatch = baidu()
  mismatch.rapid = true
  mismatch.receipt = { path: '/other/abc.txt' }
  await assert.rejects(mismatch.run(), /未确认/)
  const size = quark()
  size.rapid = true
  size.after[0].bytes--
  await assert.rejects(size.run(), /未确认/)
})

test('Cloud credentials and content are blocked on untrusted upload hosts, object paths and redirects', async () => {
  const { pcsOrigin, ossOrigin } = fixture().api
  for (const url of ['http://up.pcs.baidu.com', 'https://up.pcs.baidu.com@other.invalid',
    'https://up.pcs.baidu.com.extra.invalid', 'https://up.pcs.baidu.com:444', 'https://x.pcs.baidu.com/?leak',
    'https://x.pcs.baidu.com/path', 'https://up.pcs.baidu.com\\@other.invalid', 'https://x.pcs.baidu.com/#']) {
    assert.equal(pcsOrigin(url), '')
  }
  for (const url of ['https://other.oss-cn-test.aliyuncs.com', 'https://oss-cn-test.aliyuncs.com.invalid',
    'https://oss-cn-test.aliyuncs.com:8000', 'https://oss-cn-test.aliyuncs.com#evil']) {
    assert.equal(ossOrigin(url, 'disk-test'), '')
  }
  const untrusted = baidu()
  untrusted.server = 'https://other.invalid'
  const badObject = quark()
  badObject.pre.obj_key = 'dir/../invalid'
  const otherBucket = quark('uc')
  otherBucket.pre.upload_url = 'https://other.oss-cn-test.aliyuncs.com'
  for (const s of [untrusted, badObject, otherBucket]) {
    await assert.rejects(s.run(), /地址无效/)
    assert.equal(s.uploads.length, 0)
    released(s)
  }
  const redirected = quark()
  redirected.respond = () => ({ statusCode: 307, headers: { location: 'https://other.invalid' } })
  await assert.rejects(redirected.run(), /地址无效/)
  assert.equal(redirected.calls.length, 1)
  released(redirected)
  for (const reply of [{statusCode:429}, {body:{code:'429',status:200}}, {body:{status:200,data:{code:429}}}]) {
    const limited = quark()
    limited.respond = () => reply
    await assert.rejects(limited.run(), /请求过于频繁/)
    assert.equal(limited.calls.length, 1)
    released(limited)
  }
})

test('No merge on corrupt parts, invalid or repeated indexes, changed local files or late name conflicts', async () => {
  for (const indexes of [[1], [-1], [0, 0], ['0x0'], [null]]) {
    const s = baidu()
    s.needed = indexes
    await assert.rejects(s.run(), /分片/)
    assert.equal(s.uploads.length, 0)
    assert.equal(s.saved, false)
  }
  const bad = baidu()
  bad.badHash = true
  await assert.rejects(bad.run(), /校验/)
  assert.equal(bad.saved, false)
  const changed = quark()
  changed.onProgress = p => { if (p.phase === '正在上传') changed.stat.mtimeNs++ }
  await assert.rejects(changed.run(), /已变化/)
  assert.equal(changed.uploads.length, 0)
  assert.equal(changed.saved, false)
  const collision = baidu()
  collision.onProgress = p => { if (p.phase === '正在上传') collision.before = collision.after }
  await assert.rejects(collision.run(), /同名/)
  assert.equal(collision.saved, false)
})

test('Cancelling before final commit, failed storage acknowledgement and oversized responses prevent completion', async () => {
  for (const s of [baidu(), quark()]) {
    s.onProgress = p => { if (p.phase === '正在确认') s.pause() }
    await assert.rejects(s.run(), /已暂停/)
    assert.equal(s.saved, false)
    assert.ok(s.calls.every(c => !c.url.pathname.endsWith('/create') && !c.url.pathname.endsWith('/upload/finish')))
    released(s)
  }
  const storage = quark()
  const normal = storage.respond
  storage.respond = req => req.method === 'PUT'
    ? { headers: { etag: '0'.repeat(32) }, body: '' } : normal(req)
  await assert.rejects(storage.run(), /校验/)
  assert.equal(storage.saved, false)
  const large = quark()
  large.respond = () => ({ body: 'x'.repeat(1024 * 1024 + 1) })
  await assert.rejects(large.run(), /未接受/)
  assert.equal(large.cancels, 1)
  assert.equal(large.uploads.length, 0)
  released(large)
})

test('Cancellation, backgrounding and account switches stop all further reads and requests', async () => {
  for (const stop of [s => s.pause(), s => s.handle.onApplicationBackground(), s => { s.active = false }]) {
    const s = quark()
    s.onProgress = () => stop(s)
    await assert.rejects(s.run(), /已暂停|登录状态/)
    assert.equal(s.reads, 0)
    assert.equal(s.calls.length, 0)
    released(s)
  }
  const active = quark()
  const normal = active.respond
  let pending
  active.respond = async req => {
    if (req.method !== 'PUT') return normal(req)
    return new Promise((_resolve, reject) => {
      active.cancelRequest = () => reject(new Error('private server URL and cookie'))
      pending = active.calls.length - active.sessionCloses
      active.handle.onApplicationBackground()
    })
  }
  await assert.rejects(active.run(), /已暂停/)
  assert.equal(active.uploads.length, 1)
  assert.ok(pending >= 1 && pending <= 3)
  assert.equal(active.cancels, pending)
  assert.equal(active.saved, false)
  released(active)
})

test('Lost final acknowledgement is never replayed and raw server errors do not reach the UI', async () => {
  const s = baidu()
  const normal = s.respond
  s.respond = req => {
    if (req.url.pathname === '/api/create') throw new Error('BDUSS=private; signed-url')
    return normal(req)
  }
  await assert.rejects(s.run(), /上传结果未确认，请先刷新网盘目录核对$/)
  assert.equal(s.calls.filter(c => c.url.pathname === '/api/create').length, 1)
  released(s)
  const expired = baidu()
  expired.respond = () => ({ body: { errno: -6, msg: 'raw text' } })
  await assert.rejects(expired.run(), /登录已过期/)
  assert.equal(expired.calls.length, 1)
})

const root = '/storage/Users/currentUser/'
const uri = name => 'file://docs' + root + name
function queueFixture(tree, selected, platform = 'quark') {
  const s = fixture(platform)
  const queue = s.api.UploadQueue
  s.picker = selected.map(uri)
  s.local = new Map()
  s.remote = new Map([['0', []]])
  s.history = []
  s.events = []
  const opened = new Map()
  for (const [name, type] of Object.entries(tree)) {
    const dir = type === 'dir'
    s.local.set(root + name, { ...s.stat, ino: BigInt(s.local.size + 1), isFile: () => type === 'file',
      isSymbolicLink: () => type === 'link', isDirectory: () => dir, size: dir ? 0 : src.length })
  }
  s.fs.open = async (input, mode) => {
    const path = input.replace(/^file:\/\/docs/, '')
    if (!s.local.has(path) || !(mode & s.fs.OpenMode.NOFOLLOW)) throw new Error('not authorized')
    const file = { name: path.split('/').at(-1), path, fd: ++s.opened }
    opened.set(file.fd, path)
    return file
  }
  s.fs.stat = async fd => ({ ...s.local.get(opened.get(fd)) })
  s.fs.close = async file => {
    if (!opened.delete(file.fd)) throw new Error('double close')
    s.closed++
  }
  s.fs.lstat = async path => {
    if (!s.local.has(path)) throw new Error('outside selected tree')
    return { ...s.local.get(path) }
  }
  s.fs.listFile = async (path, { listNum }) => Array.from(s.local.keys())
    .filter(child => child.startsWith(path + '/') && !child.slice(path.length + 1).includes('/'))
    .slice(0, listNum).map(child => child.slice(path.length + 1))
  let serial = 0
  s.createFolder = (parent, name) => {
    const id = platform === 'baidu' ? (parent === '0' ? '' : parent) + '/' + name : 'dir' + ++serial
    const grant = platform === 'baidu' ? '92233720368547' + ++serial : ''
    s.remote.get(parent).push({ id, grant, folder: true, name })
    s.remote.set(id, [])
    s.history.push('mkdir ' + name)
  }
  const prepared = new Map()
  s.respond = req => {
    if (req.url.pathname.endsWith('/upload/pre')) {
      const task_id = 'task-' + prepared.size
      prepared.set(task_id, JSON.parse(req.body))
      return { body: { status: 200, data: { task_id } } }
    }
    if (req.url.pathname.endsWith('/update/hash')) {
      const { pdir_fid: parent, file_name: name, size: bytes } = prepared.get(JSON.parse(req.body).task_id)
      const id = 'obj' + ++serial
      s.remote.get(parent).push({ id, name, folder: false, bytes })
      s.history.push('save ' + name)
      return { body: { status: 200, data: { finish: true, fid: id } } }
    }
    throw new Error('unexpected request')
  }
  s.queue = queue
  s.pick = (folder = false) => queue.pick(s.context, platform, '0', folder)
  queue.onSaved((where, parent) => s.events.push([where, parent]))
  return s
}

async function settled(s) {
  for (let check = 0; check < 100; check++) {
    await new Promise(resolve => setImmediate(resolve))
    if (!s.queue.rows().some(row => row.active)) return s.queue.rows()
  }
  throw new Error('queue did not settle')
}

test('Multi-select survives page detach, deduplicates picker results and exposes snapshots without credentials or local URIs', async () => {
  const s = queueFixture({ 'a.txt': 'file', 'b.txt': 'file' }, ['a.txt', 'a.txt', 'b.txt'])
  const changes = []
  const detach = s.queue.watch(rows => { changes.push(rows) })
  assert.equal(await s.pick(), 2)
  detach()
  const count = changes.length
  const rows = await settled(s)
  assert.equal(s.options.maxSelectNumber, 500)
  assert.equal(changes.length, count)
  assert.equal(rows.length, 2)
  assert.ok(rows.every(r => r.finished && !r.active && !r.retryable && r.done === src.length && r.completed === 1))
  assert.deepEqual(s.history, ['save a.txt', 'save b.txt'])
  assert.deepEqual(s.events, [['quark', '0'], ['quark', '0']])
  assert.doesNotMatch(JSON.stringify([rows, changes]), /__pus|__puus|file:\/\/|currentUser|task_id/)
  rows[0].name = 'changed'
  assert.notEqual(s.queue.rows()[0].name, 'changed')
  released(s)
})

test('Quark and UC reject simultaneous preflight replies reusing a live server task id', async () => {
  for (const platform of ['quark', 'uc']) {
    const s = queueFixture({ 'a.txt': 'file', 'b.txt': 'file' }, ['a.txt', 'b.txt'], platform)
    const normal = s.respond
    let ready, count = 0
    const both = new Promise(resolve => { ready = resolve })
    s.respond = async req => {
      if (!req.url.pathname.endsWith('/upload/pre')) return normal(req)
      if (++count === 2) ready()
      await both
      return { body: { status: 200, data: { task_id: 'task-0' } } }
    }
    assert.equal(await s.pick(), 2)
    const rows = await settled(s)
    assert.equal(count, 2)
    assert.ok(rows.every(row => !row.finished && !row.active && !row.completed))
    assert.ok(s.calls.every(req => req.url.pathname.endsWith('/upload/pre')))
    assert.deepEqual(s.history, [])
    // A stale task id must neither remain in memory nor prevent a fresh user pick.
    s.respond = normal
    s.picker = [uri('a.txt')]
    assert.equal(await s.pick(), 1)
    assert.ok((await settled(s))[0].finished)
    assert.deepEqual(s.history, ['save a.txt'])
    released(s)
  }
})

test('duplicate hash tasks journal both targets and a late negative reply cannot clear their receipts', () => {
  for (const platform of ['quark', 'uc']) for (const full of [false, true]) {
    const { UploadSession } = fixture(platform).api
    const events = []
    const create = name => Object.assign(Object.create(UploadSession.prototype), {
      platform, binding: {ownerId: 'local'}, current: () => true, sent: false,
      beforeSubmit() {
        events.push(name)
        if (name === 'b' && full) throw new Error('copy-history')
      },
      afterDecline() {events.push('declined')},
      clients: new Set([{cancel() {events.push('cancel')}}])
    })
    const a = create('a'), b = create('b')
    a.bindQuarkTask('shared')
    a.submitted = true
    assert.throws(() => b.bindQuarkTask('shared'), full ? /copy-history/ : /receipt/)
    a.submitted = false
    b.submitted = false
    assert.deepEqual(events, ['a', 'cancel', 'b'])
    for (const session of [a, b]) {
      assert.equal(session.submitted, true)
      assert.throws(() => session.check(), /receipt/)
    }
  }
})

test('a duplicate Quark id during a submitted hash quarantines both names after cancellation', async () => {
  const s = queueFixture({ 'a.txt': 'file', 'b.txt': 'file' }, ['a.txt', 'b.txt'])
  let started, count = 0
  const hashing = new Promise(resolve => { started = resolve })
  s.respond = async req => {
    if (req.url.pathname.endsWith('/upload/pre')) {
      if (++count === 2) await hashing
      return { body: { status: 200, data: { task_id: 'reused' } } }
    }
    if (req.url.pathname.endsWith('/update/hash')) {
      started()
      return new Promise((_, reject) => { s.cancelRequest = () => reject(new Error('cancelled')) })
    }
    throw new Error('unexpected request')
  }
  assert.equal(await s.pick(), 2)
  const rows = await settled(s)
  assert.equal(s.calls.filter(req => req.url.pathname.endsWith('/update/hash')).length, 1)
  assert.ok(rows.every(row => row.uncertain && !row.retryable && !row.finished))
  for (const row of rows) {
    s.queue.remove(row.id)
    s.picker = [uri(row.name)]
    await assert.rejects(s.pick(), /未确认/)
  }
  released(s)
})

test('Folder selection respects the native capability, empty directories, nested paths and symbolic-link boundaries', async () => {
  const s = queueFixture({ Docs: 'dir', 'Docs/Empty': 'dir', 'Docs/child': 'dir',
    'Docs/child/a.txt': 'file', 'Docs/elsewhere': 'link' }, ['Docs'])
  s.device.sdkApiVersion = 18
  assert.equal(s.queue.supportsFolder('quark'), false)
  await assert.rejects(s.pick(true), /不支持选择文件夹/)
  assert.equal(s.opened, 0)
  s.device.sdkApiVersion = 26
  assert.equal(await s.pick(true), 1)
  const [row] = await settled(s)
  assert.equal(s.options.maxSelectNumber, 1)
  assert.equal(s.options.selectMode, 1)
  assert.equal(row.skipped, 1)
  assert.equal(row.files, 1)
  assert.ok(row.folder && row.finished)
  assert.deepEqual(s.history, ['mkdir Docs', 'mkdir Empty', 'mkdir child', 'save a.txt'])
  assert.equal(s.remote.get('dir2').length, 0)
  assert.equal(s.remote.get('dir3')[0].name, 'a.txt')
  assert.deepEqual(s.events[0], ['quark', '0'])
  released(s)
})

test('Paused folders resume only remaining files and recheck all completed identities before continuing', async () => {
  for (const scenario of ['resume', 'quick-resume', 'file-replaced', 'directory-replaced']) {
    const s = queueFixture({ Docs: 'dir', 'Docs/a.txt': 'file', 'Docs/b.txt': 'file' }, ['Docs'])
    s.queue.setConcurrency(1) // Pause precisely between the first and second commits.
    const off = s.queue.onSaved(() => {
      if (s.history.at(-1) === 'save a.txt') {
        const id = s.queue.rows()[0].id
        s.queue.pause(id)
        if (scenario === 'quick-resume') s.queue.start(id)
      }
    })
    assert.equal(await s.pick(true), 1)
    const [paused] = await settled(s)
    off()
    if (scenario === 'quick-resume') {
      assert.ok(paused.finished && paused.completed === 2)
      assert.deepEqual(s.history, ['mkdir Docs', 'save a.txt', 'save b.txt'])
      released(s)
      continue
    }
    assert.ok(paused.retryable && paused.completed === 1 && paused.done === src.length)
    if (scenario === 'file-replaced') s.remote.get('dir1')[0].id = 'replaced'
    if (scenario === 'directory-replaced') s.remote.get('0')[0].id = 'replaced'
    s.queue.start(paused.id)
    const [result] = await settled(s)
    assert.equal(result.finished, scenario === 'resume')
    assert.equal(result.retryable, false)
    if (scenario === 'resume') {
      assert.deepEqual(s.history, ['mkdir Docs', 'save a.txt', 'save b.txt'])
      assert.equal(result.completed, 2)
    } else {
      assert.match(result.error, /已变化/)
      assert.deepEqual(s.history, ['mkdir Docs', 'save a.txt'])
    }
    released(s)
  }
})

test('Resuming checks completed siblings in one listing and performs fresh checks for the pending file', async () => {
  const s = queueFixture({ Root: 'dir', 'Root/a': 'file', 'Root/b': 'file', 'Root/c': 'file' }, ['Root'])
  s.queue.setConcurrency(1)
  const off = s.queue.onSaved(() => {
    if (s.history.at(-1) === 'save b') s.queue.pause(s.queue.rows()[0].id)
  })
  await s.pick(true)
  const [paused] = await settled(s)
  off()
  assert.equal(paused.completed, 2)
  const before = s.lists
  s.queue.start(paused.id)
  assert.ok((await settled(s))[0].finished)
  // Root identity, completed siblings, new file vacancy, new file receipt.
  assert.equal(s.lists - before, 4)
  assert.deepEqual(s.history, ['mkdir Root', 'save a', 'save b', 'save c'])
  released(s)
})

test('Baidu rejects a replaced directory even when its path and file names match', async () => {
  const s = queueFixture({ Folder: 'dir', 'Folder/sub': 'dir' }, ['Folder'], 'baidu')
  const off = s.queue.onSaved(() => s.queue.pause(s.queue.rows()[0].id))
  await s.pick(true)
  const [paused] = await settled(s)
  off()
  assert.ok(paused.retryable)
  const folder = s.remote.get('0')[0]
  assert.equal(folder.id, '/Folder')
  folder.grant = '92233720368547999'
  s.queue.start(paused.id)
  const [result] = await settled(s)
  assert.match(result.error, /已变化/)
  assert.deepEqual(s.history, ['mkdir Folder'])
  released(s)
})

test('A lost create response locks the selected folder and its child even after removing the row', async () => {
  const s = queueFixture({ Folder: 'dir', 'Folder/a.txt': 'file' }, ['Folder'])
  const normal = s.respond
  s.respond = req => {
    if (req.url.pathname.endsWith('/update/hash')) throw new Error('lost response')
    return normal(req)
  }
  await s.pick(true)
  const [row] = await settled(s)
  assert.ok(row.uncertain && !row.active && !row.finished && !row.retryable)
  const calls = s.calls.length
  s.queue.start(row.id)
  s.queue.remove(row.id)
  assert.deepEqual(s.queue.rows(), [])
  await assert.rejects(s.pick(true), /未确认/)
  s.picker = [uri('Folder/a.txt')]
  await assert.rejects(s.queue.pick(s.context, 'quark', 'dir1'), /未确认/)
  s.cookie = '__pus=renewed; __puus=rotated'
  await assert.rejects(s.queue.pick(s.context, 'quark', 'dir1'), /未确认/)
  assert.equal(s.calls.length, calls)
  // A distinct account can select the same folder id and name.
  s.accountId = 'account-2'
  s.cookie = '__pus=other; __puus=other2'
  s.respond = normal
  assert.equal(await s.queue.pick(s.context, 'quark', 'dir1'), 1)
  const [other] = await settled(s)
  assert.ok(other.finished)
  released(s)
})

test('Queue restart is explicit after failure, rejects changed sources and cannot use a different account', async () => {
  for (const mode of ['retry', 'changed', 'switched', 'revoked']) {
    const s = queueFixture({ 'a.txt': 'file' }, ['a.txt'])
    const normal = s.respond
    s.respond = () => { throw new Error('socket failure') }
    await s.pick()
    const [first] = await settled(s)
    assert.ok(first.retryable && !first.uncertain)
    await assert.rejects(s.pick(), /重复/)
    if (mode === 'changed') s.local.get(root + 'a.txt').ino++
    if (mode === 'switched') s.cookie = '__pus=other; __puus=other2'
    if (mode === 'revoked') s.active = false
    s.respond = normal
    s.queue.start(first.id)
    const [second] = await settled(s)
    assert.equal(second.finished, mode === 'retry')
    assert.equal(second.retryable, false)
    if (mode !== 'retry') {
      assert.equal(s.calls.length, 1)
      assert.equal(s.history.length, 0)
      assert.match(second.error, /登录状态|已变化/)
    } else assert.deepEqual(s.history, ['save a.txt'])
    released(s)
  }
})

test('Backgrounding blocks file reads until visible again and never restarts a manually paused task', async () => {
  for (const manual of [true, false]) {
    const s = queueFixture({ 'a.txt': 'file' }, ['a.txt'])
    const off = s.queue.watch(([row]) => {
      if (row?.phase !== '检查文件') return
      if (manual) s.queue.pause(row.id)
      s.handle.onApplicationBackground()
    })
    await s.pick()
    const [paused] = await settled(s)
    off()
    assert.ok(paused.retryable && !paused.active)
    assert.equal(s.reads, 0)
    s.handle.onApplicationForeground()
    if (manual) {
      assert.equal(s.queue.rows()[0].active, false)
      s.queue.start(paused.id)
    }
    assert.equal((await settled(s))[0].finished, true)
    assert.deepEqual(s.history, ['save a.txt'])
    released(s)
  }
})

test('Folder preflight rejects duplicate, escaping and excessively deep paths before making any cloud change', async () => {
  for (const shape of ['duplicate', 'escape', 'depth']) {
    const tree = { Folder: 'dir' }
    if (shape === 'duplicate') Object.assign(tree, { 'Folder/a': 'file', 'Folder/A': 'file' })
    if (shape === 'depth') for (let i = 1; i <= 64; i++) tree['Folder' + '/x'.repeat(i)] = 'dir'
    const s = queueFixture(tree, ['Folder'])
    if (shape === 'escape') s.fs.listFile = async () => ['../other']
    await s.pick(true)
    const [row] = await settled(s)
    assert.equal(row.finished, false)
    assert.equal(row.retryable, false)
    assert.equal(s.lists, 0)
    assert.deepEqual(s.history, [])
    assert.equal(s.reads, 0)
    released(s)
  }
})

test('Quark and UC cannot replace a conflicting task, state or receipt hash with a same-size directory entry', async () => {
  for (const platform of ['quark', 'uc']) {
    for (const [stage, fields] of [
      ['pre', { state: false }], ['pre', { sha1: '1'.repeat(40) }],
      ['hash', { task_id: 'different' }], ['hash', { state: false }], ['hash', { md5: '1'.repeat(32) }],
      ['hash', { status: 'failed' }], ['hash', { status: 500 }],
      ['hash', { finish: 'unknown' }], ['finish', { task_id: 'different' }], ['finish', { state: false }],
      ['finish', { sha1: '1'.repeat(40) }], ['finish', { finish: false }],
      ['finish', { outer: { md5: '1'.repeat(32) } }]
    ]) {
      const s = quark(platform)
      s.rapid = stage === 'hash'
      const normal = s.respond
      s.respond = request => {
        const response = normal(request)
        if (request.url.pathname.endsWith('/' + stage)) {
          if (fields.outer) Object.assign(response.body, fields.outer)
          else Object.assign(response.body.data, { fid: 'id1' }, fields)
        }
        return response
      }
      await s.queue.pick(s.context, platform, '0')
      const [row] = await settled(s)
      assert.equal(row.finished, false, platform + ' ' + stage + ' ' + JSON.stringify(fields))
      assert.equal(row.uncertain, stage !== 'pre')
      if (stage !== 'finish') assert.equal(s.uploads.length, 0)
      s.queue.remove(row.id)
      released(s)
    }
  }
})

test('a confirmed Baidu name conflict allows a manual retry but an inconsistent precreate remains locked', async () => {
  for (const errno of [-8, 31061]) {
    const s = baidu()
    const normal = s.respond
    s.respond = () => ({ body: { errno } })
    await s.queue.pick(s.context, 'baidu', '0')
    const [refusal] = await settled(s)
    assert.ok(!refusal.finished && !refusal.uncertain && refusal.retryable)
    assert.match(refusal.error, /同名/)
    assert.equal(s.calls.length, 1)
    s.respond = normal
    s.queue.start(refusal.id)
    assert.equal((await settled(s))[0].finished, true)
    s.queue.remove(refusal.id)
    released(s)
  }
  for (const body of [
    { errno: -8, return_type: 2, info: { fs_id: '90' } }, { errno: -8, success: 1 },
    { errno: 0 }, { errno: 0, return_type: 1, fs_id: '90', uploadid: 'task', block_list: [] }
  ]) {
    const s = baidu()
    s.respond = () => ({ body })
    await s.queue.pick(s.context, 'baidu', '0')
    const [row] = await settled(s)
    assert.ok(row.uncertain && !row.retryable && !row.finished)
    s.queue.remove(row.id)
    await assert.rejects(s.queue.pick(s.context, 'baidu', '0'), /未确认/)
    assert.equal(s.calls.length, 1)
    released(s)
  }
})

test('copying to each cookie drive uses the selected cloud name and type instead of the private cache filename', async () => {
  for (const platform of ['quark', 'uc', 'baidu']) {
    const s = platform === 'baidu' ? baidu() : quark(platform)
    s.name = 'original'
    s.after[0].name = 'photo.jpg'
    let disposed = 0
    const source = {
      name: 'photo.jpg', bytes: src.length,
      valid() { return true },
      async prepare(check, progress) {
        check()
        progress(src.length)
        return s.fs.open('/cache/original', s.fs.OpenMode.READ_ONLY)
      },
      cancel() {},
      async dispose() {
        assert.equal(s.opened, s.closed)
        disposed++
      }
    }
    assert.equal(await s.queue.copy(s.context, platform, '0', [source]), 1)
    const [row] = await settled(s)
    assert.ok(row.finished && row.copying, row.error)
    assert.equal(row.name, source.name)
    assert.equal(disposed, 1)
    if (platform === 'baidu') {
      assert.equal(new URLSearchParams(s.calls[0].body).get('path'), '/photo.jpg')
      assert.equal(s.calls.find(c => c.url.pathname.endsWith('/superfile2')).body.fields.file.remoteFileName, source.name)
    } else {
      const fields = JSON.parse(s.calls[0].body)
      assert.equal(fields.file_name, source.name)
      assert.equal(fields.format_type, 'image/jpeg')
    }
    s.queue.remove(row.id)
    released(s)
  }
})

test('Baidu destination identity stays pinned from selection through staging and final commit',async()=>{
  for (const stage of ['before','download','commit','ok']) {
    const s=baidu()
    const expected='900719925474099319'
    s.folderId=stage==='before'?'9289':expected
    const respond=s.respond
    s.respond=req=>{
      if(stage==='commit' && req.url.pathname.endsWith('/superfile2')) s.folderId='7779'
      return respond(req)
    }
    let prepared=0
    const source={name:'abc.txt',bytes:src.length,valid:()=>true,cancel(){},async dispose(){},
      async prepare(){
        prepared++
        if(stage==='download') s.folderId='934584'
        return s.fs.open('/cache/original',s.fs.OpenMode.READ_ONLY)
      }}
    await s.queue.copy(s.context,'baidu','/docs',[source],expected)
    const [result]=await settled(s)
    assert.equal(prepared,stage==='before'?0:1)
    assert.equal(s.calls.filter(c=>c.url.pathname.endsWith('/create')).length,stage==='ok'?1:0)
    assert.equal(s.calls.filter(c=>c.url.pathname.endsWith('/precreate')).length,['ok','commit'].includes(stage)?1:0)
    assert.equal(result.finished,stage==='ok',result.error)
    if(stage!=='ok') assert.match(result.error,/已变化/)
    assert.equal(result.uncertain,false)
  }
  const s=baidu()
  await assert.rejects(s.queue.pick(s.context,'baidu','/docs'),/已变化/)
  assert.equal(s.opened,0)
})
