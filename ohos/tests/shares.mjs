// Protocol fixtures only. No network, credentials or user data.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['core/Providers.ts','core/Links.ts','cloud/ExtraShares.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('rcp', 'util', stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { ExtraShares, parseLinks, canList }')

function browse(address, fixtures, code = '') {
  const calls = []
  const rcp = {
    Request: class {
      constructor(url, method, headers, content) {
        this.url = new URL(url)
        this.method = method
        this.headers = {...headers}
        this.body = content ? JSON.parse(content) : undefined
      }
    },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect, false)
      return {
        async fetch(req) {
          calls.push(req)
          const payload = fixtures.shift()
          assert.ok(payload, 'unexpected request')
          req.destination(new TextEncoder().encode(typeof payload === 'string' ? payload : JSON.stringify(payload)).buffer)
          return { statusCode: 200 }
        },
        cancel() {}, close() {}
      }
    }
  }
  const api = build(rcp, { generateRandomUUID: () => 'fixture', TextDecoder: { create: () => ({ decodeToString: value => new TextDecoder().decode(value) }) } })
  const [link] = api.parseLinks(address)
  assert.ok(api.canList(link.platform))
  if (code) link.code = code
  return { calls, session: new api.ExtraShares(link) }
}

test('123 nested listing retains long integer IDs, page cursor and passcode', async () => {
  const { session, calls } = browse('https://www.123pan.com/s/test', [
    '{"code":0,"data":{"InfoList":{"list":[{"FileId":9876543210987654321,"FileName":"目录","Type":1}]},"Next":"1"}}',
    { code: 0, data: { infoList: [{ FileId: 3, FileName: 'a', Type: 0, Size: 99 }], Next: -1 } }
  ], 'xY10')
  const list = await session.list('52')
  assert.equal(list[0].id, '9876543210987654321')
  assert.equal(list[0].folder, true)
  assert.equal(list[1].bytes, 99)
  assert.equal(calls[1].url.searchParams.get('Page'), '2')
  assert.equal(calls[0].url.searchParams.get('ParentFileId'), '52')
  assert.equal(calls[0].url.searchParams.get('SharePwd'), 'xY10')
})

test('Tianyi requires verification before a protected share can be listed', async () => {
  const link = 'https://cloud.189.cn/web/share?code=s123'
  const first = { fileId: '10', isFolder: 1, shareType: 3 }
  await assert.rejects(browse(link, [first]).session.list(''), /验证/)
  const { session, calls } = browse(link, [first, { shareId: '992' }, {
    fileListAO: { count: 2, folderList: [{ id: '51', name: 'sub' }], fileList: [{ id: '9', name: 'a', size: '5' }] }
  }], 'CODE')
  assert.equal((await session.list(''))[1].bytes, 5)
  assert.equal(calls[2].headers.Cookie, 'share_992=CODE')
  assert.equal(calls[2].url.searchParams.get('shareDirFileId'), '10')
})

test('Guangya preserves the page cursor and detects loops', async () => {
  const { session, calls } = browse('https://www.guangyapan.com/s/test', [
    { data: { accessToken: 'grant' } },
    { data: { files: [{ fileId: 21, fileName: 'A', resType: '2' }], cursor: 100, total: 200 } },
    { data: { files: [{ fileId: 22, fileName: 'B', resType: '1' }], cursor: 200, total: 200 } }
  ])
  assert.equal((await session.list(''))[0].folder, true)
  assert.equal(calls[2].body.cursor, 100)
  assert.equal(calls[1].body.accessToken, 'grant')
  const repeated = { files: [], hasMore: true, cursor: 100 }
  await assert.rejects(browse('https://www.guangyapan.com/s/test',
    [{ accessToken: 'grant' }, repeated, repeated]).session.list(''), /完整目录/)
})

test('PikPak passes only the share grant to child pages', async () => {
  const { session, calls } = browse('https://mypikpak.com/s/id', [
    { pass_code_token: 'page grant' }, { files: [{ id: 'dir', name: 'sub', kind: 'drive#folder' }] }
  ], 'abcd')
  assert.equal((await session.list('abc'))[0].folder, true)
  assert.equal(calls[1].url.searchParams.get('parent_id'), 'abc')
  assert.equal(calls[1].url.searchParams.get('pass_code_token'), 'page grant')
  assert.equal(calls[1].url.searchParams.has('pass_code'), false)
})

test('CTFile restricts server-provided addresses and decodes table rows without executing scripts', async () => {
  const link = 'https://www.ctfile.com/d/111-222'
  await assert.rejects(browse(link, [{ code: 200, file: { url: 'https://example.org/bad' } }]).session.list(''))
  const { session, calls } = browse(link, [
    { code: 200, file: { url: '/list.php?folder_id=0&k=ok', folder_id: 34 } },
    { iTotalDisplayRecords: 2, aaData: [
      ['<a onclick="load_subdir(123,\'abc\')">视频</a>'],
      ['<input value="f42"><a href="/f/11-42">A &amp; B</a>']
    ] }
  ])
  const files = await session.list('')
  assert.equal(calls[1].url.searchParams.get('folder_id'), '34')
  assert.equal(files[0].folder, true)
  assert.equal(files[1].name, 'A & B')
})

test('Canceled sessions stay offline and never reveal the passcode', async () => {
  const { session, calls } = browse('https://cloud.189.cn/t/test', [], '123')
  session.cancel()
  await assert.rejects(session.list(''), /已停止/)
  assert.equal(calls.length, 0)
})
