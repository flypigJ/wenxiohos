// Native picker, file descriptors, account binding, directory reads and every
// RCP exchange are in-memory fixtures. No file grants or network are used.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const modules = ['media/MediaFormat.ts', 'cloud/AccountCookies.ets',
  ...['UploadFile', 'UploadSession', 'BaiduUpload', 'QuarkUpload', 'PersonalUpload']
    .map(name => 'cloud/uploads/' + name + '.ets')]
const code = modules.map(path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8'))
  .join('\n').replace(/^(?:import .+|export \{.+\})$/gm, '').replace(/^export /gm, '')
const load = new Function('fs', 'hash', 'util', 'picker', 'AccountStore', 'accountCookie', 'Personal', 'rcp', 'netdiskAgent',
  stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn { PersonalUpload, pcsOrigin, ossOrigin }')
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
    stat: { isFile: () => true, location: 1, size: bytes.length, mtime: 1700000000, mtimeNs: 2n, ino: 3n },
    before: [], after: [{ id: 'id1', name: 'abc.txt', bytes: bytes.length, folder: false, grant: '9223372036854775807' }],
    directory: '0', sessionCloses: 0, cancels: 0, handle: undefined
  }
  const fs = {
    OpenMode: { READ_ONLY: 0 },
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
  const accountStore = { watching: () => () => state.active }
  class Personal {
    constructor(id, login, pin) { state.owner = [id, login, pin] }
    async list(parent) {
      state.lists++
      state.listed = parent
      return state.saved ? state.after : state.before
    }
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
  state.api = load(fs, hash, util, picker, accountStore, async () => state.cookie, Personal, rcp, 'app')
  state.context = { getApplicationContext: () => app }
  state.run = () => {
    state.job = new state.api.PersonalUpload(platform, state.directory)
    return state.job.pickAndUpload(state.context, p => {
      state.progress.push(p)
      state.onProgress?.(p)
    })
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
  assert.equal(empty.options.maxSelectNumber, 1)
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
    assert.deepEqual(s.openedAs, [s.picker[0], 0])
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

test('Baidu hashes the whole file, slice and blocks, sends only the requested part and preserves 64-bit file IDs', async () => {
  const bytes = Buffer.concat([Buffer.alloc(blockSize, 18), Buffer.from('tail')])
  const s = baidu(bytes)
  s.directory = '/中文 & images'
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
    s.onProgress = p => { if (p.phase === '正在确认') s.job.cancel() }
    await assert.rejects(s.run(), /取消/)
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
  for (const stop of [s => s.job.cancel(), s => s.handle.onApplicationBackground(), s => { s.active = false }]) {
    const s = quark()
    s.onProgress = () => stop(s)
    await assert.rejects(s.run(), /取消|后台|登录状态/)
    assert.equal(s.reads, 0)
    assert.equal(s.calls.length, 0)
    released(s)
  }
  const active = quark()
  const normal = active.respond
  active.respond = async req => {
    if (req.method !== 'PUT') return normal(req)
    return new Promise((_resolve, reject) => {
      active.cancelRequest = () => reject(new Error('private server URL and cookie'))
      active.handle.onApplicationBackground()
    })
  }
  await assert.rejects(active.run(), /后台/)
  assert.equal(active.uploads.length, 1)
  assert.equal(active.cancels, 1)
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
