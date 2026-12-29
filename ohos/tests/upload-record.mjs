// Synthetic API and storage. Run the actual upload queue, account-bound
// DriveTransport, RecordDisk, file reader, multipart and confirmation logic.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, createHmac } from 'node:crypto'
import { loadDrive } from './support/drive.mjs'

const hash = { createHash(name) {
  const digest = createHash(name)
  return { update: bytes => digest.update(Buffer.from(bytes)), digest: () => digest.digest('hex') }
} }
const cryptoFramework = {
  createSymKeyGenerator(name) {
    assert.equal(name, 'HMAC')
    return { convertKey: async ({ data }) => Buffer.from(data) }
  },
  createMac(name) {
    let mac
    return { init: async key => { mac = createHmac(name, key) }, update: async ({ data }) => mac.update(data),
      doFinal: async () => ({ data: new Uint8Array(mac.digest()) }) }
  }
}
const md5 = data => createHash('md5').update(data).digest('hex')
const secret = 'temporary-signing-key'
const session = 'temporary-session+key/abc='
const storageAccount = 'temporary-id'
const credentials = { accessKeyId: storageAccount, secretAccessKey: secret, sessionToken: session,
  expiration: new Date(Date.now() + 3600000).toISOString() }
const account = 'app-secret+example:private'
const vod = '1500033322.vodpro-upload.com'
const qiniu = 'upload.qiniup.com'
const name = '资料.txt'
const parent = 'd:24'
const fileId = '9876543210123456789'
const token = 'process-job'
const job = 'temp-upload-id'
const qiniuToken = (options = {}) => 'key:signature:' + Buffer.from(JSON.stringify({
  scope: 'wpanstore-lanzou', deadline: Math.floor(Date.now() / 1000) + 3600, ...options
})).toString('base64url')

function verifyVod(req, body) {
  const { headers, method, url } = req
  assert.equal(url.hostname, vod)
  assert.equal(url.pathname, '/9b5hmmeuqkg00qf/' + body.pathKey)
  assert.equal(headers['x-cos-security-token'], session)
  const signature = Object.fromEntries(new URLSearchParams(headers.Authorization))
  assert.equal(signature['q-ak'], storageAccount)
  assert.equal(signature['q-key-time'], signature['q-sign-time'])
  const [start, end] = signature['q-key-time'].split(';').map(Number)
  assert.ok(end > start && end - start <= 601)
  const meta = !url.searchParams.has('uploadId')
  const signed = { host: vod, 'x-cos-security-token': session }
  if (meta) {
    signed['x-amz-meta-callback'] = headers['x-amz-meta-callback']
    const callback = JSON.parse(Buffer.from(headers['x-amz-meta-callback'], 'base64').toString())
    assert.equal(callback.callbackMode, 'HTTP_ASYNC')
    assert.deepEqual(JSON.parse(callback.callbackBody), { ...body, fileSize: body.fileSize * 1024 })
  } else assert.equal(headers['x-amz-meta-callback'], undefined)
  const keys = [...url.searchParams.keys()].sort()
  const names = Object.keys(signed).sort()
  const args = keys.map(k => k.toLowerCase() + '=' + encodeURIComponent(url.searchParams.get(k))).join('&')
  const fields = names.map(k => k + '=' + encodeURIComponent(signed[k])).join('&')
  const digest = createHash('sha1').update([method.toLowerCase(), url.pathname, args, fields, ''].join('\n')).digest('hex')
  const time = signature['q-key-time']
  const key = createHmac('sha1', secret).update(time).digest('hex')
  assert.equal(signature['q-signature'], createHmac('sha1', key).update('sha1\n' + time + '\n' + digest + '\n').digest('hex'))
  assert.equal(signature['q-header-list'], names.join(';'))
  assert.equal(signature['q-url-param-list'], keys.join(';').toLowerCase())
}

function fixture(platform, opts = {}) {
  const plane = platform === 'feijipan'
  const host = plane ? 'api.feijipan.com' : 'apis.ilanzou.com'
  const prefix = plane ? '/app' : '/proved'
  const login = Object.freeze({ platform, access: account, client: '', device: opts.noDevice ? '' : 'device-example',
    cookie: false, subject: '73' })
  const state = { active: true, requests: [], objects: [], parts: [], rows: [], pre: 0, polls: 0, commits: 0, closed: 0 }
  const bytes = Buffer.alloc(opts.size || 1267, 17)
  bytes[bytes.length - 1] = 55
  const kib = Math.max(1, plane ? Math.round(bytes.length / 1024) : Math.ceil(bytes.length / 1024))
  const saved = { fileName: name, fileId, folderId: '24', fileSize: kib, fileType: 1 }
  if (opts.exists) state.rows.push({ ...saved, fileName: name.toUpperCase() })
  const stat = { size: bytes.length, ino: 32n, mtimeNs: 42n, mtime: 20, ctimeNs: 17n, location: 1,
    isFile: () => true, isSymbolicLink: () => false }
  const fs = {
    stat: async () => ({ ...stat }),
    read: async (_fd, buffer, { offset, length }) => {
      new Uint8Array(buffer).set(bytes.subarray(offset, offset + length))
      return length
    }, close: async () => { state.closed++ }
  }
  const grant = opts.grant ?? (plane ? credentials : qiniuToken())
  const add = () => state.rows.push({ ...saved, ...opts.listing })
  function control(req) {
    const { url, headers, method } = req
    state.requests.push(req)
    assert.equal(url.hostname, host)
    assert.equal(headers.Cookie, undefined)
    assert.equal(headers.Authorization, undefined)
    if (url.pathname === (plane ? '/ws/getUuid' : '/unproved/getUuid')) {
      assert.ok(opts.noDevice)
      assert.equal(method, 'GET')
      assert.equal(url.searchParams.get('uuid'), '')
      assert.equal(url.searchParams.get('devCode'), '')
      assert.equal(url.searchParams.has('appToken'), false)
      assert.equal(req.body, undefined)
      assert.ok(!url.href.includes(encodeURIComponent(login.access)))
      if (opts.switchDevice) state.active = false
      return { code: 200, uuid: opts.device ?? 'transient-browser-id' }
    }
    assert.equal(url.searchParams.get('uuid'), login.device || 'transient-browser-id')
    assert.equal(url.searchParams.get('devCode'), login.device || 'transient-browser-id')
    assert.equal(url.searchParams.get('appToken'), url.pathname === '/unproved/7n/results' ? null : account)
    const body = req.body ? JSON.parse(req.body) : {}
    const path = url.pathname
    if (path === prefix + '/record/file/list') {
      assert.equal(method, 'GET')
      assert.equal(url.searchParams.get('folderId'), '24')
      return { code: 200, list: state.rows, totalPage: 1, folderId: opts.wrongDirectory ? '25' : '24' }
    }
    if (path === prefix + '/user/account/map') {
      return { code: 200, map: { userId: opts.wrongUser ? '74' : '73', account: opts.badName ? '../bad' : 'owner_8' } }
    }
    if (path === '/app/user/info/map' && plane) return { code: 200, map: { userId: opts.mixed ? '74' : '73' } }
    if (path === prefix + '/file/folder/save') {
      assert.equal(method, 'POST')
      assert.deepEqual(body, { folderId: '24', folderName: 'photos', folderDesc: '' })
      state.rows.push({ fileType: 2, folderId: '55', folderName: 'photos', parentId: '24' })
      return { code: 200, list: [{ id: opts.badFolder ? '26' : '55', parentId: '24' }] }
    }
    if (path === (plane ? '/app/vod/getUpToken' : '/proved/7n/getUpToken')) {
      state.pre++
      state.body = body
      assert.equal(method, 'POST')
      assert.equal(body.md5, md5(bytes))
      assert.equal(body.fileName, name)
      assert.equal(body.fileId, '')
      assert.equal(body.fileSize, kib)
      assert.equal(body.folderId, '24')
      if (plane) {
        assert.equal(body.userId, '73')
        assert.equal(body.fileType, 1)
        assert.match(body.pathKey, /^storage\/files\/\d{4}\/\d{2}\/\d{2}\/8\/owner_8\/\d{13}[a-f0-9]{32}\.gz$/)
      } else assert.equal(body.type, 1)
      if (opts.lostGrant) throw new Error('network: ' + url.href)
      if (opts.rapid) {
        add()
        return { code: 200, upToken: '-1', map: { fileId, ...opts.receipt } }
      }
      if (opts.changed) stat.mtimeNs++
      if (opts.rewrite) bytes[0]++
      if (opts.switched) state.active = false
      if (opts.late) add()
      return { code: 200, upToken: grant, ...opts.pre }
    }
    assert.equal(path, plane ? '/ws/vod/results' : '/unproved/7n/results')
    assert.equal(method, plane ? 'GET' : 'POST')
    assert.equal(url.searchParams.get(plane ? 'token' : 'tokenList'), plane ? state.body.pathKey : token)
    state.polls++
    const waiting = opts.pending || opts.wait && state.polls === 1
    if (!waiting) add()
    const result = waiting ? { status: 0 } : { status: 1, fileId, ...opts.receipt }
    return plane ? { code: 200, map: result } : { code: 200, list: [result] }
  }
  function storage(req) {
    const { url, body, headers, method } = req
    state.objects.push(req)
    assert.equal(url.protocol, 'https:')
    assert.equal(headers.Cookie, undefined)
    assert.equal(headers.Host, undefined)
    for (const value of [url.href, JSON.stringify(headers), JSON.stringify(body)]) {
      if (value) assert.ok(!value.includes(account) && !value.includes(secret))
    }
    if (plane) verifyVod(req, state.body)
    else {
      assert.equal(url.hostname, qiniu)
      if (url.pathname === '/') {
        assert.equal(method, 'POST')
        assert.equal(body.token, grant)
        assert.equal(body.fname, name)
        assert.match(body.key, /^disk\/\d{4}\/\d{2}\/\d{2}\/owner_8\/\d{13}\.rar$/)
        assert.ok(Buffer.from(body.file.contentOrPath.content).equals(bytes))
        assert.equal(headers.Authorization, undefined)
      } else {
        assert.equal(headers.Authorization, 'UpToken ' + grant)
        const path = /^\/buckets\/wpanstore-lanzou\/objects\/([A-Za-z0-9_=-]+)\/uploads(?:\/temp-upload-id(?:\/\d+)?)?$/.exec(url.pathname)
        assert.ok(path)
        assert.match(Buffer.from(path[1], 'base64url').toString(), /^disk\/\d{4}\/\d{2}\/\d{2}\/owner_8\/\d{13}\.rar$/)
      }
    }
    if (opts.redirect) return { http: 307 }
    if (method === 'POST' && (url.searchParams.has('uploads') || url.pathname.endsWith('/uploads'))) {
      const identifier = opts.badJob ? '../escape' : job
      return { raw: plane ? '<InitiateMultipartUploadResult><UploadId>' + identifier + '</UploadId></InitiateMultipartUploadResult>' :
        JSON.stringify({ uploadId: identifier }) }
    }
    if (method === 'PUT') {
      const payload = Buffer.from(body)
      state.parts.push(payload)
      if (opts.stop) state.cancel()
      if (opts.latePart && !state.rows.length) add()
      if (!plane || url.searchParams.has('partNumber')) {
        const number = String(state.parts.length)
        if (plane) {
          assert.equal(url.searchParams.get('partNumber'), number)
          assert.equal(url.searchParams.get('uploadId'), job)
        } else assert.ok(url.pathname.endsWith('/' + job + '/' + number))
        const sum = opts.wrongTag ? '0'.repeat(32) : md5(payload)
        return plane ? { etag: sum } : { raw: JSON.stringify({ etag: 'part-' + number, md5: sum }) }
      }
      assert.ok(payload.equals(bytes))
    } else if (url.pathname !== '/') {
      assert.equal(method, 'POST')
      assert.ok(Buffer.concat(state.parts).equals(bytes))
      if (plane) {
        assert.equal(url.searchParams.get('uploadId'), job)
        for (const part of state.parts) assert.ok(body.includes(md5(part)))
      } else assert.deepEqual(JSON.parse(body), { fname: name,
        parts: state.parts.map((_p, i) => ({ partNumber: i + 1, etag: 'part-' + (i + 1) })) })
    }
    state.commits++
    if (opts.lost) throw new Error('lost ' + secret)
    if (opts.reject) return { raw: plane ? '<Error>denied</Error>' : JSON.stringify({ success: false, token }) }
    if (plane) return method === 'PUT' ? { etag: md5(bytes) } :
      { raw: '<CompleteMultipartUploadResult><Key>' + state.body.pathKey + '</Key></CompleteMultipartUploadResult>' }
    return { raw: JSON.stringify({ token }) }
  }
  const rcp = {
    Request: class { constructor(url, method, headers, body) { Object.assign(this, { url: new URL(url), method, headers, body }) } },
    MultipartForm: class { constructor(fields) { Object.assign(this, fields) } },
    createSession: ({ requestConfiguration }) => ({
      close() {}, cancel() {},
      async fetch(req) {
        try {
          assert.equal(requestConfiguration.transfer.autoRedirect, false)
          if (!req.destination) {
            const data = control(req)
            if ((opts.denial && req.url.pathname.endsWith('/getUpToken')) ||
              (opts.expiredResult && req.url.pathname.endsWith('/results'))) {
              return { statusCode: opts.http ?? 200, headers: {}, toString: () => JSON.stringify(opts.denial ?? {code:-2}) }
            }
            const redirect = opts.controlRedirect && state.pre || opts.deviceRedirect && req.url.pathname.endsWith('/getUuid')
            return { statusCode: redirect ? 302 : 200, headers: {}, toString: () => JSON.stringify(data) }
          }
          const reply = storage(req)
          if (reply.raw) req.destination(new TextEncoder().encode(reply.raw).buffer)
          return { statusCode: reply.http ?? 200, headers: { etag: reply.etag ?? '' } }
        } catch (e) { if (e.code === 'ERR_ASSERTION') state.assertion = e; throw e }
      }
    })
  }
  const AccountStore = { active: () => state.active ? login : undefined, valid: x => state.active && x === login,
    confirm: async x => state.active && x === login, ownerId: () => 'fixture-owner', watching: () => () => state.active }
  const api = loadDrive(['drives/Transport.ets', 'drives/RecordDisk.ets',
    ...['UploadFile', 'ObjectUpload', 'RecordUploadStorage', 'RecordUpload', 'UploadSession',
      'PersonalUpload', 'UploadSelection', 'UploadTask', 'UploadQueue'].map(s => 'uploads/' + s + '.ets')],
    ['UploadSession', 'UploadQueue', 'UploadFile', 'sendFile', 'uploadObjectRoute'],
    { rcp, hash, fs, cryptoFramework, AccountStore, UploadRow: undefined, extension: () => 'txt', mimeOf: () => 'text/plain',
      deviceInfo: { sdkApiVersion: 26 }, recordField: async () => 'mock-stamp', setInterval: () => 1, clearInterval: () => {} })
  const client = (directory = parent) => new api.UploadSession(platform, directory, account, () => state.active)
  state.session = client
  state.run = async () => {
    const active = client()
    state.cancel = () => active.close()
    const file = new api.UploadFile({ fd: 1, name }, { ...stat }, () => active.check(), () => {})
    try { return await api.sendFile(active, file, account) }
    finally {
      state.submitted = active.submitted
      active.close()
      if (state.assertion) throw state.assertion
    }
  }
  state.copy = async () => {
    const queue = api.UploadQueue
    const source = { name, bytes: bytes.length, valid: () => true, prepare: async () => ({ fd: 1, name: 'temp' }),
      cancel() {}, dispose: async () => {} }
    await queue.copy({ getApplicationContext: () => ({ on() {}, off() {} }) }, platform, parent, [source])
    for (let i = 0; i < 40 && queue.rows()[0].active; i++) await new Promise(resolve => setImmediate(resolve))
    if (state.assertion) throw state.assertion
    return queue.rows()[0]
  }
  return state
}

for (const platform of ['ilanzou', 'feijipan']) {
  const chunk = (platform === 'feijipan' ? 4 : 8) * 1024 * 1024
  test(platform + ' distinguishes a rejected initial grant from a possibly saved object', async () => {
    for (const opts of [{denial:{code:-2}}, {denial:{code:401, success:false}},
      {denial:{message:'expired'}, http:401}]) {
      const s = fixture(platform, opts)
      const row = await s.copy()
      assert.equal(row.uncertain, false)
      assert.match(row.error, /登录已过期/)
      assert.equal(s.pre, 1)
      assert.equal(s.objects.length, 0)
    }
    for (const opts of [{denial:{code:-2, upToken:'-1'}}, {denial:{code:401, map:{fileId:'123'}}},
      {denial:{fileId:'123'}, http:401}, {expiredResult:true}]) {
      const s = fixture(platform, opts)
      const row = await s.copy()
      assert.ok(row.uncertain && !row.finished && !row.retryable)
      assert.equal(s.pre, 1)
      assert.equal(s.commits, opts.expiredResult ? 1 : 0)
    }
  })
  test(platform + ' refreshes a missing browser UUID once per upload session, without account credentials', async () => {
    const s = fixture(platform, { noDevice: true })
    assert.equal(await s.run(), 'f:' + fileId)
    assert.equal(s.requests.filter(r => r.url.pathname.endsWith('/getUuid')).length, 1)
    for (const options of [{ device: '' }, { device: 'bad?token' }, { switchDevice: true }, { deviceRedirect: true }]) {
      const invalid = fixture(platform, { ...options, noDevice: true })
      await assert.rejects(invalid.run(), /account|list/)
      assert.equal(invalid.requests.length, 1)
      assert.equal(invalid.objects.length, 0)
    }
  })
  test(platform + ' uploads an exact selected file, a directory and a queued cross-drive copy', async () => {
    const s = fixture(platform, { wait: true })
    assert.equal(await s.run(), 'f:' + fileId)
    assert.equal(s.pre, 1)
    assert.equal(s.commits, 1)
    assert.equal(s.polls, 2)
    assert.equal((await fixture(platform).session().directory('photos', '')).id, 'd:55')
    const parts = fixture(platform, { size: chunk + 11 })
    const row = await parts.copy()
    assert.equal(row.finished, true, row.error)
    assert.deepEqual(parts.parts.map(data => data.length), [chunk, 11])
    assert.equal(parts.closed, 1)
    assert.equal(parts.commits, 1)
    assert.ok(!JSON.stringify(row).includes(account))
  })

  test(platform + ' refuses stale owners, changed directories, existing names and unconfirmed folder creation', async () => {
    const invalid = fixture(platform)
    for (const dir of ['d:0', 'f:24', '24', 'd:24/21', 'd:01']) assert.throws(() => invalid.session(dir))
    for (const options of [{ exists: true }, { wrongDirectory: true }, { wrongUser: true }, { badName: true },
      ...(platform === 'feijipan' ? [{ mixed: true }] : [])]) {
      const s = fixture(platform, options)
      await assert.rejects(s.run(), /duplicate|list|account/)
      assert.equal(s.objects.length, 0)
      assert.equal(s.pre, 0)
    }
    const bad = fixture(platform, { badFolder: true })
    await assert.rejects(bad.session().directory('photos', ''), /replaced|receipt/)
    assert.equal(bad.objects.length, 0)
  })

  test(platform + ' validates instant creation against the file ID and the current directory', async () => {
    const success = fixture(platform, { rapid: true })
    assert.equal(await success.run(), 'f:' + fileId)
    assert.equal(success.objects.length, 0)
    for (const change of [{ receipt: { fileId: '' } }, { receipt: { folderId: '64' } },
      { receipt: { success: false } }, { receipt: { fileName: 'other' } }, { receipt: { userId: '888' } },
      { listing: { fileId: '999' } }, { listing: { fileSize: 54 } }]) {
      const bad = fixture(platform, { ...change, rapid: true })
      await assert.rejects(bad.run(), /receipt|refused/)
      assert.equal(bad.objects.length, 0)
      assert.equal(bad.pre, 1)
      assert.equal(bad.submitted, true)
    }
  })

  test(platform + ' never sends file data on a challenged, expired, mismatched, leaked or redirected grant', async () => {
    const grants = platform === 'feijipan' ?
      [{ ...credentials, sessionToken: account }, { ...credentials, accessKeyId: account },
        { ...credentials, sessionToken: '' }, { ...credentials, expiration: '2020-01-01T00:00:00Z' },
        { ...credentials, expiration: 'malformed' }, { ...credentials, secretAccessKey: 'invalid\nvalue' },
        { ...credentials, endpoint: 'https://other.invalid/' }] :
      [qiniuToken({ scope: 'another-storage-bucket' }), qiniuToken({ deadline: 10 }), qiniuToken({ insertOnly: 0 }),
        qiniuToken({ callbackUrl: 'https://outside.invalid' }), qiniuToken({ x: account }), qiniuToken({ fsizeLimit: 20 }),
        qiniuToken({ saveKey: 'another-object' }), 'opaque']
    for (const options of [...grants.map(grant => ({ grant })), { pre: { code: -1 } }, { pre: { success: false } },
      { pre: { folderId: '25' } }, { pre: { userId: '3' } }, { pre: { map: { success: false } } },
      { controlRedirect: true }, { switched: true }, { changed: true }, { late: true }, { rewrite: true }]) {
      const s = fixture(platform, options)
      await assert.rejects(s.run(), error => !error.message.includes(account), JSON.stringify(options))
      assert.equal(s.pre, 1)
      assert.equal(s.objects.length, 0)
    }
  })

  test(platform + ' stops multipart writes on a stale part, a late conflict, cancellation or failed checksum', async () => {
    for (const failure of ['wrongTag', 'badJob', 'stop', 'latePart', 'redirect']) {
      const s = fixture(platform, { size: chunk + 15, [failure]: true })
      await assert.rejects(s.run(), /cancel|checksum|receipt|duplicate|host/)
      assert.equal(s.commits, 0)
      assert.equal(s.polls, 0)
      assert.equal(s.submitted, false)
      assert.equal(s.objects.some(r => r.method === 'DELETE'), false)
    }
  })

  test(platform + ' does not replay a possibly committed upload or reveal an authenticated URL', async () => {
    for (const options of [{ lostGrant: true }, { lost: true }, { reject: true }, { pending: true },
      { receipt: { token: 'other' } }, { receipt: { fileId: 'wrong' } }, { receipt: { status: 2 } },
      { receipt: { folderId: '46' } }, { receipt: { md5: 'bad' } }]) {
      const s = fixture(platform, options)
      const row = await s.copy()
      assert.equal(row.finished, false)
      assert.equal(row.uncertain, true, JSON.stringify(options))
      assert.equal(row.retryable, false)
      assert.equal(s.pre, 1)
      assert.equal(s.commits, options.lostGrant ? 0 : 1)
      assert.equal(s.closed, 1)
      assert.doesNotMatch(JSON.stringify(row), /https:|app-secret|temporary-|device-example|appToken/)
      if (options.pending) assert.equal(s.polls, platform === 'feijipan' ? 60 : 30)
    }
  })
}
