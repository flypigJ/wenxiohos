// Local equivalents of upstream cloud_share_compatibility_test.dart:439–605.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { loadDrive } from './support/drive.mjs'

const endpoint = '/v2/file/get_download_url'
const detail = '/v2/file/get'
const link = 'https://cdn.example/original?sig=A%2Bb%2F%3D&keep=1&keep=2'
const original = { drive_id: 'drive', file_id: 'item', size: 4, download_url: link }
const preview = 'https://cdn.example/preview'

function fixture(primary, fallback = original, status = 200, listing) {
  const login = { platform: 'aliyun', access: 'fixture', device: 'device', subject: 'owner', cookie: false }
  const state = { calls: [], current: true }
  const AccountStore = {
    valid: row => row === login && state.current,
    confirm: async row => AccountStore.valid(row)
  }
  const rcp = {
    Request: class {
      constructor(url, method, headers, body) {
        this.url = new URL(url)
        this.path = this.url.pathname
        Object.assign(this, { method, headers, body: JSON.parse(body) })
      }
    },
    createSession(options) {
      assert.equal(options.requestConfiguration.transfer.autoRedirect, false)
      return { close() {}, cancel() {}, async fetch(req) {
        let reply
        let statusCode = 200
        if (req.path === '/v2/user/get') reply = { user_id: 'owner', resource_drive_id: 'drive' }
        else if (req.path === '/users/v1/users/device/create_session') reply = { result: true }
        else if (req.path === '/adrive/v3/file/list') {
          reply = listing ?? { items: [{ file_id: 'item', type: 'file', size: 4, name: 'clip.mp4' }] }
        } else {
          state.calls.push(req)
          if (req.path === detail) reply = fallback
          else {
            reply = typeof primary === 'function' ? primary(state) : primary
            statusCode = status
          }
        }
        return { statusCode, headers: { location: 'https://third.example/' },
          toString: () => typeof reply === 'string' ? reply : JSON.stringify(reply) }
      } }
    }
  }
  const { Aliyun, DriveTransport } = loadDrive(['drives/Transport.ets', 'drives/Aliyun.ets'],
    ['Aliyun', 'DriveTransport'], { AccountStore, rcp, signDevice: async () => ({ signature: 'fixture', publicKey: 'dummy' }) })
  const drive = new Aliyun(login, new DriveTransport(login))
  return Object.assign(state, { drive, api: new DriveTransport(login),
    run: async () => drive.direct((await drive.list('0'))[0]) })
}

test('Aliyun list or item denials prevent both original and detail requests', async () => {
  const item = { file_id: 'item', type: 'file', size: 4, name: 'clip.mp4' }
  for (const listing of [{ items: [{ ...item, allowDownload: false }] }, { items: [item], disable_download: true }]) {
    const v = fixture(original, original, 200, listing)
    await assert.rejects(v.run())
    assert.equal(v.calls.length, 0)
  }
})

test('Aliyun picks the explicit original first and retains the exact signed URL', async () => {
  for (const body of [{ download_url: link }, { cdn_url: link }, { url: link },
    { download_url: link, cdn_url: preview, url: preview },
    { download_url: 'https://cdn.example/bad\nheader', cdn_url: link, url: preview }]) {
    const v = fixture(body)
    assert.equal(await v.run(), link)
    assert.deepEqual(v.calls.map(r => r.path), [endpoint])
    const fields = v.drive.downloadHeaders(link)
    assert.equal(fields.Referer, 'https://www.aliyundrive.com/')
    assert.match(fields['User-Agent'], /Chrome\/131\./)
    assert.deepEqual(Object.keys(fields).sort(), ['Referer', 'User-Agent'])
  }
})

test('Aliyun queries details exactly once if the dedicated endpoint lacks an address or is unavailable', async () => {
  for (const [status, primary] of [[200, {}], [404, '<html>not found</html>'], [404, { code: 'NotFound.Api' }],
    [405, { code: 'NotFound' }], [501, { code: 'NotImplemented' }]]) {
    const v = fixture(primary, { ...original, url: preview }, status)
    assert.equal(await v.run(), link)
    assert.deepEqual(v.calls.map(r => r.path), [endpoint, detail])
    for (const req of v.calls) {
      assert.equal(req.method, 'POST')
      assert.equal(req.url.origin, 'https://api.aliyundrive.com')
      assert.equal(req.headers['X-Signature'], 'fixture')
      assert.equal(req.headers['X-Canary'], 'client=Android,app=adrive,version=v4.1.0')
      assert.equal(req.headers['X-Share-Token'], undefined)
    }
    assert.deepEqual(v.calls[1].body, { drive_id: 'drive', file_id: 'item', fields: '*', url_expire_sec: 14400 })
  }
})

test('Aliyun never turns a preview, refusal, changed identity or an unrelated HTTP failure into a download', async () => {
  for (const row of [{ file_id: 'wrong' }, { drive_id: 'backup' }, { size: 3 }, { type: 'folder' },
    { can_download: false }, { success: false }, { error: 'failed' }]) {
    const first = fixture({ ...original, ...row })
    await assert.rejects(first.run())
    assert.equal(first.calls.length, 1)
    const second = fixture({}, { ...original, ...row })
    await assert.rejects(second.run())
    assert.equal(second.calls.length, 2)
  }
  for (const fallback of [{ url: preview, cdn_url: preview }, { download_url: 'http://cdn.example/object' },
    { download_url: 'https://user@cdn.example/object' }]) {
    const v = fixture({}, fallback)
    await assert.rejects(v.run())
    assert.equal(v.calls.length, 2)
  }
  for (const [status, body] of [[302, {}], [401, {}], [403, { code: 'Forbidden' }], [404, { code: 'NotFound.FileId' }],
    [404, { code: 'NotFound', allow_download: false }], [429, {}], [500, { code: 'NotFound' }]]) {
    const v = fixture(body, original, status)
    await assert.rejects(v.run())
    assert.deepEqual(v.calls.map(r => r.path), [endpoint])
  }
  const changed = fixture(s => { s.current = false; return {} })
  await assert.rejects(changed.run(), /登录状态/)
  assert.equal(changed.calls.length, 1)
  const v = fixture({ code: 'NotFound' }, {}, 404)
  await assert.rejects(v.api.send({ path: '/v2/file/complete', method: 'POST', headers: {}, body: '{}' }))
  await assert.rejects(v.api.send({ path: endpoint, method: 'GET', headers: {}, body: '{}' }))
})
