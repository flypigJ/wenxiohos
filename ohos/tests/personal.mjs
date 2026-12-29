// Offline fixtures for the native personal drive APIs. No web login or external requests.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['core/Links.ts', 'cloud/Personal.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('webview', 'rcp', 'setTimeout',
  stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn Personal')
const file = { id: '42', name: 'demo.txt', folder: false, bytes: 10, grant: 'file-grant' }

function fixture(platform, data) {
  const calls = []
  const state = { value: 'fixture', reads: [], closed: 0 }
  const webview = { WebCookieManager: { async fetchCookie(url) { state.reads.push(url); return state.value } } }
  const rcp = {
    Request: class {
      constructor(url, method, headers, body) {
        this.url = new URL(url)
        this.method = method
        this.headers = headers
        this.body = body ? JSON.parse(body) : undefined
      }
    },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect, false)
      return {
        async fetch(req) {
          calls.push(req)
          const record = data.shift()
          assert.ok(record)
          return { statusCode: record.http ?? 200, toString: () => JSON.stringify({ status: record.statusCode ?? 200, data: record }) }
        },
        close() { state.closed++ }, cancel() {}
      }
    }
  }
  const Personal = build(webview, rcp, fn => fn())
  return { account: new Personal(platform), calls, state }
}

test('Quark identifies the account and sends scoped requests even for reserved folder characters', async () => {
  const { account, calls, state } = fixture('quark', [{ nickname: 'Tester', total_capacity: 99 }, {
    list: [{ fid: '7', file_name: 'notes', dir: true }, { fid: '7', file_name: 'notes' }]
  }])
  await account.connect()
  assert.equal(account.name, 'Tester')
  assert.equal(account.total, 99)
  const items = await account.list('a&b=3')
  assert.equal(items.length, 1)
  assert.equal(items[0].folder, true)
  assert.equal(calls[1].url.searchParams.get('pdir_fid'), 'a&b=3')
  assert.ok(calls.every(request => request.url.origin === 'https://drive-pc.quark.cn' &&
    request.headers.Cookie === 'fixture' && request.headers.Origin === 'https://pan.quark.cn'))
  assert.deepEqual(state.reads, Array(2).fill('https://drive-pc.quark.cn/1/clouddrive/'))
  assert.equal(state.closed, 2)
})

test('A change of login, logout or panel dismissal stops subsequent mutations', async () => {
  const { account, state, calls } = fixture('uc', [{}])
  await account.connect()
  state.value = 'different'
  await assert.rejects(account.remove(file), /变更/)
  state.value = ''
  await assert.rejects(account.move(file, 'new'), /登录/)
  account.close()
  await assert.rejects(account.writeName('', 'folder'), /取消/)
  assert.equal(calls.length, 1)
  assert.throws(() => fixture('unknown', []), /未接入/)
})

test('UC share waits for the final task and uses a private seven-day link', async () => {
  const { account, calls } = fixture('uc', [{ task_id: '1' }, { task_status: 2, share_id: 'x' }, { passcode: 'Z8f3' }])
  await assert.rejects(account.share(file, '12'), /四位/)
  assert.equal(await account.share(file, 'Z8f3'), 'https://drive.uc.cn/s/x 提取码：Z8f3')
  assert.equal(calls[0].body.expired_type, 3)
  assert.equal(calls[0].body.public_search, 0)
  assert.equal(calls[0].body.url_type, 2)
  assert.equal(calls[1].url.searchParams.get('task_id'), '1')
  assert.ok(calls.every(req => req.url.origin === 'https://pc-api.uc.cn'))
})

test('Rejects foreign share URLs, redirects and download responses for other files', async () => {
  for (const share_url of ['https://pan.quark.cn.example.org/s/a', 'http://pan.quark.cn/s/a', 'https://pan.quark.cn:3030/s/a']) {
    await assert.rejects(fixture('quark', [{ share_id: 'x' }, { share_url }]).account.share(file, 'ab12'), /域名/)
  }
  const { account, calls } = fixture('quark', [{ http: 302 }, [{ fid: '3', url: 'https://example.org/x' }],
    [{ fid: '42', download_url: 'https://example.org/item' }]])
  await assert.rejects(account.list(''), /有效/)
  await assert.rejects(account.direct(file), /直链/)
  assert.equal(await account.direct(file), 'https://example.org/item')
  assert.equal(calls.length, 3)
})

test('Folder creation, rename and move preserve file IDs and reject invalid names', async () => {
  const { account, calls } = fixture('uc', [{ fid: '7' }, {}, {}])
  await assert.rejects(account.writeName('', ' .. '), /文件名/)
  await assert.rejects(account.writeName('', 'a/b'), /文件名/)
  await account.writeName('', ' first ')
  await account.writeName('', 'second', file)
  await account.move(file, '7')
  assert.equal(calls[0].body.pdir_fid, '0')
  assert.equal(calls[0].body.file_name, 'first')
  assert.deepEqual(calls[1].body, { fid: '42', file_name: 'second' })
  assert.equal(calls[2].body.to_pdir_fid, '7')
  assert.deepEqual(calls[2].body.filelist, ['42'])
})

test('Save requires matching share grants and surfaces failed async tasks', async () => {
  const { account, calls } = fixture('quark', [{ task_id: '1' }, { status: 3 }])
  await assert.rejects(account.save(file, '', 'id', 'parent'), /缺失/)
  await assert.rejects(account.save(file, 'token', 'id', 'parent'), /失败/)
  assert.equal(calls[0].body.to_pdir_fid, '0')
  assert.deepEqual(calls[0].body.fid_token_list, ['file-grant'])
  assert.deepEqual(calls[0].body.fid_list, ['42'])
})
