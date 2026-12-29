// Protocol fixtures only. No network, credentials or user data.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/ExtraShares.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('rcp', 'util', 'planeTime', 'packShare', 'unpackShare', 'woHeader', stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { ExtraShares, parseLinks, canList }')

function browse(address, fixtures, code = '') {
  const calls = []
  const rcp = {
    Request: class {
      constructor(url, method, headers, content) {
        this.url = new URL(url)
        this.method = method
        this.headers = {...headers}
        this.body = content?.startsWith('{') ? JSON.parse(content) : content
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
  const api = build(rcp, { generateRandomUUID: () => 'fixture', TextDecoder: { create: () => ({ decodeToString: value => new TextDecoder().decode(value) }) } },
    async () => 'fixture', async s => s, async s => s, async () => ({ key: 'ShareFileDetail' }))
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

test('Baidu short IDs, share verification and nested paths use a scoped cookie', async () => {
  const { session, calls } = browse('https://pan.baidu.com/s/1Foo_x?pwd=abcd', [
    { errno: 0, randsk: 'A%2BB%3D' },
    { errno: 0, list: [{ isdir: 1, path: '/视频', server_filename: '视频' }] },
    { errno: 0, randsk: 'A%2BB%3D' },
    { errno: 0, list: [{ isdir: 0, fs_id: 4, server_filename: 'clip', size: '23' }] }
  ])
  const files = await session.list('')
  assert.equal(files[0].id, '/视频')
  assert.equal(calls[0].url.searchParams.get('surl'), 'Foo_x')
  assert.equal(new URLSearchParams(calls[0].body).get('pwd'), 'abcd')
  assert.equal(calls[1].headers.Cookie, 'BDCLND=A%2BB%3D')
  assert.equal(calls[1].url.searchParams.get('sekey'), 'A+B=')
  assert.equal((await session.list(files[0].id))[0].bytes, 23)
  assert.equal(calls[3].url.searchParams.get('dir'), '/视频')
  assert.equal(calls[3].url.searchParams.get('root'), '0')
  assert.ok(calls.every(call => call.url.origin === 'https://pan.baidu.com'))
})

test('Baidu stops when verification requires a challenge', async () => {
  const { session, calls } = browse('https://pan.baidu.com/share/init?surl=Foo', [{ errno: -62 }], 'abcd')
  await assert.rejects(session.list(''))
  assert.equal(calls.length, 1)
})

test('Lanzou reads public page form fields, nested folders and sizes', async () => {
  const html = '<div class="mbxfolder"><a href="/subname"><span>Sub</span></a></div>' +
    '<script>var folder_id=123; var tt="a"; var kk="b"; $.ajax({url:"/filemoreajax.php",' +
    'data:{"lx":2,"fid":folder_id,"t":tt,"k":kk,"pwd":pwd}});</script>'
  const { session, calls } = browse('https://author.lanzouu.com/bFolder123', [
    html, { zt: 1, text: [{ id: 'iMovie', name_all: '文件.mp4', size: '1.5 M' }] }, { zt: 2 }
  ], 'p2')
  const files = await session.list('')
  assert.equal(files[0].name, 'Sub')
  assert.equal(files[0].id, '/subname')
  assert.equal(files[1].bytes, 1572864)
  assert.equal(new URLSearchParams(calls[1].body).get('k'), 'b')
  assert.equal(new URLSearchParams(calls[1].body).get('pwd'), 'p2')
  assert.equal(new URLSearchParams(calls[2].body).get('pg'), '2')
  assert.ok(calls.every(call => call.url.origin === 'https://author.lanzouu.com'))
})

test('Lanzou rejects external forms and untrusted folder paths', async () => {
  const { session, calls } = browse('https://www.lanzouu.com/b123', [
    '<script>$.ajax({url:"https://example.net/filemoreajax.php",data:{lx:2,fid:34,t:"a",k:"b"}})</script>'
  ], 'code')
  await assert.rejects(session.list('//example.net/path'))
  await assert.rejects(session.list(''))
  assert.equal(calls.length, 1)
  assert.equal(calls[0].body, undefined)
})

test('Mobile directory uses the resolved password and exact parent, no sign-in data', async () => {
  const {session,calls} = browse('https://yun.139.com/w/i/test', [
    {resultCode:0,data:{getOutLinkGeneralResp:{outLinkGeneral:[{passwd:'demo'}]}}},
    {resultCode:0,data:{getOutLinkInfoResp:{caLst:[{caID:'d',caName:'child'}],coLst:[{coID:'f',coName:'demo',coSize:5}]}}}
  ])
  const rows = await session.list('parent')
  assert.deepEqual(rows.map(r => r.id), ['d','f'])
  assert.equal(calls[1].body.getOutLinkInfoReq.pCaID,'parent')
  assert.equal(calls[1].body.getOutLinkInfoReq.passwd,'demo')
  assert.ok(calls.every(r=>!r.headers.Cookie && !r.headers.Authorization))
})

test('Wopan rejects unavailable nested listings and displays explicitly shared entries only', async () => {
  const {session,calls} = browse('https://pan.wo.cn/?shareId=abc&shareCode=pass', [
    {STATUS:'200',RSP:{RSP_CODE:'0000',DATA:[{id:'42',name:'folder',type:0}]}}
  ])
  assert.equal((await session.list(''))[0].folder,true)
  assert.deepEqual(JSON.parse(calls[0].body.body.param),{shareId:'abc',shareCode:'pass'})
  await assert.rejects(session.list('42'), /登录/)
  assert.equal(calls.length,1)
})

test('Feijipan hash route expands folder, preserves code and converts KiB to bytes', async () => {
  const {session,calls} = browse('https://www.feijipan.com/#/s/AbcD?code=6543', [
    {code:200,uuid:'fixture-1234'}, {code:200,list:[]},
    {code:200,totalPage:1,list:[{fileList:[{fileType:1,fileId:3,fileName:'hello',fileSize:1.5}]}]}
  ])
  assert.equal((await session.list('20'))[0].bytes,1536)
  assert.equal(calls[2].url.searchParams.get('folderId'),'20')
  assert.equal(calls[2].url.searchParams.get('code'),'6543')
})

test('115 shares carry code and parent across pages, stop at counts and reject missing rows', async () => {
  const address = 'https://115cdn.com/s/Abc123?password=Q2w3'
  const {session,calls}=browse(address,[
    '{"state":true,"data":{"count":2,"list":[{"cid":99999999999999991,"n":"folder"}]}}',
    {state:true,data:{count:2,list:[{file_id:'8',file_name:'readme',file_size:'32'}]}}
  ])
  const rows=await session.list('7')
  assert.equal(rows[0].id,'99999999999999991')
  assert.equal(rows[1].bytes,32)
  assert.equal(calls[1].url.searchParams.get('offset'),'1')
  assert.ok(calls.every(c=>c.url.host==='115cdn.com' && c.url.searchParams.get('cid')==='7' &&
    c.url.searchParams.get('receive_code')==='Q2w3' && !c.headers.Cookie))
  await assert.rejects(browse(address,[{state:true,data:{count:1,list:[]}}]).session.list(''))
  await assert.rejects(browse(address,[{state:false}]).session.list(''))
})
