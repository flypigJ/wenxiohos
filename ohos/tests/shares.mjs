// Protocol fixtures only. No network, credentials or user data.
import { createHash } from 'node:crypto'
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { loadDrive } from './support/drive.mjs'

const {duckFileMatches} = loadDrive(['drives/Guangya.ts'], ['duckFileMatches'])

const source = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/Capabilities.ts','cloud/ShareCapabilities.ts','cloud/ContentLinks.ts','cloud/BaiduContent.ets','cloud/CookieDrive.ets','cloud/LanzouContent.ets',
  'cloud/shares/WeiyunShare.ets','cloud/shares/WopanShare.ets','cloud/shares/BaiduShare.ets','cloud/shares/ShareContent.ets','cloud/Pan123Listing.ets','cloud/ExtraShares.ets','cloud/ShareSession.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('duckFileMatches', 'rcp', 'util', 'planeTime', 'packShare', 'unpackShare', 'woHeader', 'accountCookie', 'recordField', 'AccountStore', 'hash', 'setTimeout', stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { ExtraShares, ShareSession, parseLinks, canList, shareReceipt }')

function browse(address, fixtures, code = '', read = async()=>'', timer = setTimeout) {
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
          const fixture = fixtures.shift()
          const payload = typeof fixture === 'function' ? fixture(req) : fixture
          assert.ok(payload, 'unexpected request')
          if (req.method === 'HEAD') return {statusCode:payload.http??200,headers:payload.headers??{}}
          const body=typeof payload === 'string' ? payload : JSON.stringify(payload)
          if (!req.destination) return {statusCode:payload.http??200,toString:()=>body}
          req.destination(new TextEncoder().encode(body).buffer)
          return { statusCode: payload.http ?? 200, cookies: payload.cookies ?? [] }
        },
        cancel() {}, close() {}
      }
    }
  }
  const api = build(duckFileMatches, rcp, { generateRandomUUID: () => 'fixture', TextEncoder:class {encodeInto(s){return new TextEncoder().encode(s)}}, TextDecoder: { create: () => ({ decodeToString: value => new TextDecoder().decode(value) }) } },
    async () => 'fixture', async s => s, async s => s, async () => ({ key: 'ShareFileDetail' }), read,
    async (ts,plane) => { assert.match(ts, /^\d+$/); assert.equal(plane,false); return 'premium-time' },
    {watching:id=>{assert.ok(['baidu','tianyi'].includes(id));return ()=>true}},
    {createHash:name=>{const h=createHash(name);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}}, timer)
  const [link] = api.parseLinks(address)
  assert.ok(api.canList(link.platform))
  if (code) link.code = code
  return { calls, session: new api.ExtraShares(link), share: new api.ShareSession(link) }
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

test('Tianyi H5 paths and encoded access labels use only the verified share ID and official endpoints', async () => {
  const address = 'https://h5.cloud.189.cn/share.html#/t/First123'
  const suffix = encodeURIComponent('（访问码：m6h5）')
  const {session, calls} = browse(address + suffix, [
    {fileId:'10', isFolder:1, shareType:3}, {shareId:'992'},
    {fileListAO:{count:0, folderList:[], fileList:[]}}
  ])
  await session.list('')
  assert.equal(calls[0].url.searchParams.get('shareCode'), 'First123')
  assert.equal(calls[1].url.searchParams.get('accessCode'), 'm6h5')
  assert.ok(calls.every(req => req.url.origin === 'https://cloud.189.cn' && !req.url.href.includes(suffix)))
  for (const value of [address + '?code=Other', address + '?accessCode=Ab12&accessCode=Cd34',
    address + '?redirect=' + suffix, address.replace('#/t/', '#/folder/t/'), address + encodeURIComponent(suffix),
    'https://cloud.189.cn/web/share?code=First123&code=Second456', 'https://other.cloud.189.cn/t/First123']) {
    const invalid = browse(value, [])
    await assert.rejects(invalid.session.list(''))
    assert.equal(invalid.calls.length, 0, value)
  }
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

test('PikPak preserves the labelled GCID during restore and detects a substituted original',async()=>{
  const hash='A1'.repeat(20)
  const link='https://mypikpak.com/s/Test'
  const row={id:'video',name:'video.mp4',kind:'drive#file',size:'987',hash}
  const replies=patch=>[{pass_code_token:'page grant'},{files:[{...row,...patch}]}]
  const [file]=await browse(link,replies({})).share.list('')
  assert.equal(file.contentRevision,'gcid:'+hash.toLowerCase())
  assert.equal(file.md5,undefined)
  const request=await browse(link,replies({hash:hash.toLowerCase()})).share.prepareRestore([file],[],()=>true,true)
  assert.equal(request.items[0].contentRevision,file.contentRevision)
  for(const hash of ['B2'.repeat(20),'a'.repeat(32),{md5:'f'.repeat(32)},undefined]) {
    await assert.rejects(browse(link,replies({hash})).share.prepareRestore([file],[],()=>true,true),/变化/)
  }
  const [blocked]=await browse(link,[{pass_code_token:'t'},{files:[row],next_page_token:'next'},
    {files:[],allow_download:false}]).share.list('')
  assert.equal(blocked.downloadBlocked,true)
  const [forbidden]=await browse(link,replies({links:{'application/octet-stream':{allow_download:false}}})).share.list('')
  assert.equal(forbidden.downloadBlocked,true)
  assert.equal(forbidden.download,'')
})

test('Guangya relists a verified original MD5 without using unlabelled hashes or conflicting fields',async()=>{
  const link='https://www.guangyapan.com/s/Test'
  const digest='A1'.repeat(16)
  const row={fileId:'2',fileName:'f.bin',resType:'1',fileSize:'6'}
  const replies=patch=>[{data:{accessToken:'t'}},{data:{files:[{...row,...patch}]}}]
  const [file]=await browse(link,replies({contentHashAlgorithm:'MD5',contentHash:digest})).share.list('')
  assert.equal(file.md5,digest.toLowerCase())
  const request=await browse(link,replies({md5:digest})).share.prepareRestore([file],[],()=>true,true)
  assert.equal(request.items[0].md5,file.md5)
  for(const patch of [{contentHash:digest},{contentHashAlgorithm:'sha1',contentHash:digest},
    {md5:digest,size:8},{md5:digest,parentId:'different'},{md5:digest,MD5:'b'.repeat(32)}]) {
    assert.equal((await browse(link,replies(patch)).share.list(''))[0].md5,undefined)
    await assert.rejects(browse(link,replies(patch)).share.prepareRestore([file],[],()=>true,true),/变化/)
  }
  const [blocked]=await browse(link,[{data:{accessToken:'t'}},{allowDownload:false,data:{files:[row]}}]).share.list('')
  assert.equal(blocked.downloadBlocked,true)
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

// The paths, row IDs and link forms follow a2d9f03 test/ctfile_test.dart.
const ctLink = 'https://url.ctfile.com/d/12-34-abcdef?p=1234'
const ctRoot = { code: 200, file: { folder_id: 34, url: '/api.php?ids=d34&folder_id=0&k=signature' } }
const ctSub = { iTotalDisplayRecords: 1, aaData: [
  ['<input value="d56">', '<a href="javascript:void(0)" onclick="load_subdir(56, \'abc123\')">子目录</a>']
] }
const ctChild = { iTotalDisplayRecords: 1, aaData: [
  ['<input value="f78">', '<a href="#/f/tempdir-ABc123_456">sample.bin</a>']
] }

test('CTFile keeps the signed listing URL for a listed descendant in a fork and after preparing a folder download', async () => {
  const { share, calls } = browse(ctLink, [ctRoot, ctSub, ctChild])
  const [dir] = await share.list('')
  const child = share.fork()
  share.cancel()
  await child.prepareDownload('', [dir], false)
  const [file] = await child.list(dir.id, [dir])
  assert.deepEqual([file.id, file.name, file.grant, file.download],
    ['78', 'sample.bin', 'https://url.ctfile.com/f/tempdir-ABc123_456', ''])
  assert.deepEqual(calls.map(c => c.url.pathname), ['/getdir.php', '/api.php', '/api.php'])
  assert.deepEqual(calls.slice(1).map(c => c.url.searchParams.getAll('folder_id')), [['34'], ['56']])
  for (const { url } of calls.slice(1)) {
    assert.equal(url.searchParams.get('ids'), 'd34')
    assert.equal(url.searchParams.get('k'), 'signature')
    assert.equal(url.searchParams.has('passcode'), false)
  }
})

test('CTFile uses the requested root when metadata omits it and reads only unambiguous anchors', async () => {
  const { session, calls } = browse(ctLink + '&d=56&fk=abc123', [
    { code: 200, file: { url: '/api.php?ids=d34&k=a%2Bb%3D&folder_id=0&sEcho=5&iDisplayStart=100' } },
    { iTotalDisplayRecords: 2, data: [
      ['<a href="/help">帮助</a>', ...ctSub.aaData[0].map(v => v.replaceAll('56','67'))],
      ['<input value="f78">', '<a href="#">菜单</a><a href="#/f/tempdir-ABc123_456" title="A &amp; B">…</a>']
    ] }
  ])
  const rows = await session.list('')
  assert.deepEqual(rows.map(f => [f.id, f.name, f.folder]), [['67','子目录',true], ['78','A & B',false]])
  assert.equal(calls[0].url.searchParams.get('folder_id'), '56')
  assert.equal(calls[0].url.searchParams.get('fk'), 'abc123')
  assert.deepEqual(Object.fromEntries(calls[1].url.searchParams), {
    ids:'d34', k:'a+b=', folder_id:'56', iDisplayStart:'0', iDisplayLength:'100', sEcho:'1'
  })
})

test('CTFile rebuilds only a matching branch from the root and refuses unlisted children before requesting them', async () => {
  const dir = {id:'56',folder:true,name:'子目录',bytes:0}
  const { share, calls } = browse(ctLink, [ctRoot, ctSub, ctChild])
  await assert.rejects(share.list('56'))
  assert.equal(calls.length, 0)
  assert.equal((await share.list('56', [dir]))[0].id, '78')
  await assert.rejects(share.list('78'))
  await assert.rejects(share.list('56', [{...dir, name:'其他目录'}]))
  assert.equal(calls.length, 3)
  const moved = browse(ctLink, [ctRoot, ctSub])
  await assert.rejects(moved.share.list('56', [{...dir, name:'其他目录'}]))
  assert.equal(moved.calls.length, 2)
})

test('CTFile authenticates all pages of a folder before exposing its children and retires them on root refresh', async () => {
  const original = 'https://url69.ctfile.com/f/66485969-17569901563698-90650b'
  const root = {code:200,file:{folder_id:'d34',
    url:'https://webapi.ctfile.com/list.php?share=abc&folder%5Fid=0&iDisplayLength=5'}}
  const page = {iTotalDisplayRecords:2,aaData:[['<input value="f17569901563698">',
    '<a href="' + original + '">sample.bin</a>', '400 B']]}
  const { share, calls } = browse(ctLink, [root, page, {...ctSub, iTotalDisplayRecords:2}, ctRoot, {iTotalDisplayRecords:0,aaData:[]}])
  const [file,dir] = await share.list('')
  assert.equal(file.grant, original)
  assert.equal(dir.id,'56')
  assert.deepEqual(calls.slice(1).map(({url})=>[
    url.searchParams.getAll('folder_id'),url.searchParams.get('share'),url.searchParams.get('iDisplayStart'),
    url.searchParams.get('iDisplayLength'),url.searchParams.get('sEcho')
  ]),[[['34'],'abc','0','100','1'],[['34'],'abc','1','100','2']])
  assert.deepEqual(await share.list(''),[])
  await assert.rejects(share.list(dir.id))
  await assert.rejects(share.prepareDownload('',[file],false))
  assert.equal(calls.length,5)
})

test('CTFile rejects ambiguous, foreign or oversized folder and file references without granting partial rows', async () => {
  const long = '8'.repeat(33)
  for (const suffix of ['&d=' + long, '&d=11&d=12', '&d=bad']) {
    const bad = browse(ctLink + suffix, [])
    await assert.rejects(bad.share.list(''))
    assert.equal(bad.calls.length, 0)
  }
  for (const file of [{url:'/'}, {url:'//foreign.invalid/api.php'}, {url:'https://webapi.ctfile.com.evil/api.php'},
    {url:'/api.php',folder_id:long}]) {
    const bad = browse(ctLink, [{code:200,file}])
    await assert.rejects(bad.share.list(''))
    assert.equal(bad.calls.length, 1)
  }
  for (const cell of ['<input value="d12"><a onclick="load_subdir(23,\'abc\')">目录</a>',
    '<a onclick="other();load_subdir(23,\'abc\')">目录</a>', '<a href="https://foreign.invalid/f/5-42">文件</a>',
    '<input value="f12"><a href="/f/5-42">文件</a>', '<a href="/f/5-42">文件</a><a href="/d/5-43">目录</a>',
    '<input value="f' + long + '"><a href="#/f/tempdir-ABc123_456">文件</a>', '<a href="/d/5-' + long + '">目录</a>']) {
    const bad = browse(ctLink, [ctRoot, {iTotalDisplayRecords:2,aaData:[ctSub.aaData[0],[cell]]}])
    await assert.rejects(bad.share.list(''))
    await assert.rejects(bad.share.list('56'))
    assert.equal(bad.calls.length, 2)
  }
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
  assert.equal(files[1].exactBytes, false)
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

const lanFolder = '<div class="mbxfolder"><a href="/child">Sub</a></div>' +
  '<script>$.ajax({url:"/filemoreajax.php",data:{lx:2,fid:34,t:"a",k:"b"}})</script>'
const lanRow = id => ({id, name_all: id + '.txt', size: '2 K'})
const lanPage = (...ids) => ({zt: 1, text: ids.map(lanRow)})
function lanBrowser(fixtures, timer) {
  const waits = []
  const client = browse('https://www.lanzouu.com/bFolder', fixtures, 'p2', undefined, (resume, ms) => {
    waits.push(ms)
    if (timer) timer(resume)
    else resume()
  })
  return {...client, waits}
}

test('Lanzou browsing defers later pages, keeps row identities and isolates child sessions', async () => {
  const {share, calls, waits} = lanBrowser([lanFolder, lanPage('iA'), lanFolder, lanPage('iChild'),
    lanPage('iA', 'iB'), {zt: 2}, {zt: 2}])
  const first = await share.firstLanzouPage('', () => true)
  assert.deepEqual(first.map(f => f.id), ['/child', 'iA'])
  assert.equal(first[1].exactBytes, false)
  assert.equal(calls.length, 2)
  assert.deepEqual(waits, [])
  assert.ok(share.hasMoreLanzou())
  const child = share.fork()
  assert.equal(child.hasMoreLanzou(), false)
  const nested = await child.firstLanzouPage('/child', () => true)
  assert.deepEqual(nested.map(f => f.id), ['iChild'])
  const next = await share.nextLanzouPage()
  assert.deepEqual(next.map(f => f.id), ['/child', 'iA', 'iB'])
  assert.equal(first.length, 2)
  assert.equal(next[0], first[0])
  assert.equal(next[1], first[1])
  assert.deepEqual(await child.nextLanzouPage(), nested)
  assert.equal(child.hasMoreLanzou(), false)
  assert.ok(share.hasMoreLanzou())
  const complete = await share.nextLanzouPage()
  assert.notEqual(complete, next)
  assert.equal(complete[2], next[2])
  assert.equal(share.hasMoreLanzou(), false)
  await assert.rejects(share.nextLanzouPage())
  const posts = calls.filter(req => req.method === 'POST')
  assert.deepEqual(posts.map(req => new URLSearchParams(req.body).get('pg')), ['1', '1', '2', '2', '3'])
  assert.deepEqual(posts.map(req => new URL(req.headers.Referer).pathname),
    ['/bFolder', '/child', '/bFolder', '/child', '/bFolder'])
  assert.ok(posts.every(req => new URLSearchParams(req.body).get('pwd') === 'p2' && !req.headers.Cookie))
  assert.deepEqual(waits, [350, 350, 350])
})

test('Lanzou rejects a failed or changed page atomically and retries only that page', async () => {
  const {share, calls, waits} = lanBrowser([lanFolder, lanPage('iA'), {http: 429},
    {zt: 1, text: [lanRow('iB'), lanRow('../bad')]}, lanPage('iA'),
    {zt: 1, text: [lanRow('iB'), {...lanRow('iA'), size: '3 K'}]}, lanPage('iB'), {zt: 1, text: []}])
  const first = await share.firstLanzouPage('', () => true)
  for (let i = 0; i < 4; i++) {
    await assert.rejects(share.nextLanzouPage())
    assert.ok(share.hasMoreLanzou())
    assert.deepEqual(first.map(f => f.id), ['/child', 'iA'])
  }
  const next = await share.nextLanzouPage()
  assert.deepEqual(next.map(f => f.id), ['/child', 'iA', 'iB'])
  assert.equal(next[1], first[1])
  assert.deepEqual(await share.nextLanzouPage(), next)
  assert.equal(share.hasMoreLanzou(), false)
  assert.deepEqual(calls.slice(1).map(req => new URLSearchParams(req.body).get('pg')), ['1', '2', '2', '2', '2', '2', '3'])
  assert.deepEqual(waits, [350, 350, 350, 350, 350, 350])
})

test('Lanzou keeps temporary query values and request errors out of rows and later requests', async () => {
  const item = {...lanRow('iA'), id: 'iA?value=temporary%20query'}
  const {share, calls} = lanBrowser([lanFolder, {zt: 1, text: [item]},
    () => { throw new Error('https://example.invalid/?value=temporary') },
    {zt: 1, text: [{...item, id: 'iB?value=%zz'}]}, {zt: 1, text: [{...item, id: 'iA'}, lanRow('iB')]}])
  const first = await share.firstLanzouPage('', () => true)
  assert.equal(first[1].id, 'iA')
  assert.doesNotMatch(JSON.stringify(first), /temporary/)
  await assert.rejects(share.nextLanzouPage(), {message: '蓝奏目录读取失败，请稍后重试'})
  await assert.rejects(share.nextLanzouPage(), /完整目录/)
  assert.deepEqual((await share.nextLanzouPage()).map(f => f.id), ['/child', 'iA', 'iB'])
  assert.doesNotMatch(JSON.stringify(calls), /temporary/)
})

test('Lanzou keeps full listings independent and stops at a confirmed short page or single file', async () => {
  const shortPage = lanFolder + '<script>if (rows.length < 50) end()</script>'
  const file = '<title>Example.zip</title><iframe src="/fn"></iframe>'
  const {share, calls} = lanBrowser([lanFolder, lanPage('iA'), lanFolder, lanPage('iB'), lanPage('iC'), {zt: 2},
    shortPage, lanPage('iD'), file, lanFolder, lanPage('iE'), {zt: 1, text: 'invalid'}])
  const first = await share.firstLanzouPage('', () => true)
  assert.ok(share.hasMoreLanzou())
  const all = await share.list('')
  assert.deepEqual(all.map(f => f.id), ['/child', 'iB', 'iC'])
  assert.equal(share.hasMoreLanzou(), false)
  assert.deepEqual(first.map(f => f.id), ['/child', 'iA'])
  const short = await share.firstLanzouPage('', () => true)
  assert.deepEqual(short.map(f => f.id), ['/child', 'iD'])
  assert.equal(share.hasMoreLanzou(), false)
  const single = await share.firstLanzouPage('/iExample', () => true)
  assert.equal(single[0].name, 'Example.zip')
  assert.equal(share.hasMoreLanzou(), false)
  await assert.rejects(share.listAfterLogin(''), /完整目录/)
  assert.equal(calls.length, 12)
})

test('Lanzou rejects duplicate advances and invalidates a waiting page on cancel, account change or refresh', async () => {
  for (const action of ['cancel', 'account', 'refresh']) {
    let resume
    let active = true
    const {share, calls} = lanBrowser([lanFolder, lanPage('iA'), lanFolder, lanPage('iNew')], cb => { resume = cb })
    const first = await share.firstLanzouPage('', () => active)
    const pending = share.nextLanzouPage()
    await assert.rejects(share.nextLanzouPage(), /正在读取/)
    if (action === 'cancel') share.cancel()
    if (action === 'account') active = false
    if (action === 'refresh') await share.firstLanzouPage('', () => true)
    resume()
    await assert.rejects(pending)
    assert.equal(share.hasMoreLanzou(), action === 'refresh')
    assert.equal(calls.length, action === 'refresh' ? 4 : 2)
    assert.deepEqual(first.map(f => f.id), ['/child', 'iA'])
  }
})

test('Lanzou rejects replies arriving for a stale account and expires an idle form', async t => {
  let now = Date.now()
  t.mock.method(Date, 'now', () => now)
  let active = true
  const {share, calls} = lanBrowser([lanFolder, lanPage('iA'), () => {
    active = false
    return lanPage('iOld')
  }, lanFolder, lanPage('iNew')])
  const first = await share.firstLanzouPage('', () => active)
  await assert.rejects(share.nextLanzouPage(), /刷新/)
  assert.equal(share.hasMoreLanzou(), false)
  assert.deepEqual(first.map(f => f.id), ['/child', 'iA'])
  await share.firstLanzouPage('', () => true)
  now += 15 * 60 * 1000
  await assert.rejects(share.nextLanzouPage(), /刷新/)
  assert.equal(share.hasMoreLanzou(), false)
  assert.equal(calls.length, 5)
})

test('Lanzou paging enforces the original host, path, page and cumulative file bounds', async () => {
  const other = browse('https://www.123pan.com/s/test', [])
  await assert.rejects(other.share.firstLanzouPage('', () => true))
  assert.equal(other.calls.length, 0)
  const {share, calls} = lanBrowser([lanFolder, ...Array.from({length: 100}, (_, n) => lanPage('i' + n))])
  await assert.rejects(share.firstLanzouPage('//elsewhere.example/share', () => true))
  await assert.rejects(share.firstLanzouPage('', () => false))
  assert.equal(calls.length, 0)
  await share.firstLanzouPage('', () => true)
  for (let n = 2; n < 100; n++) await share.nextLanzouPage()
  await assert.rejects(share.nextLanzouPage(), /完整目录/)
  assert.equal(calls.length, 101)
  const many = lanBrowser([lanFolder, {zt: 1, text: Array.from({length: 9999}, (_, n) => lanRow('i' + n))},
    lanPage('iExtra'), {zt: 2}])
  const first = await many.share.firstLanzouPage('', () => true)
  assert.equal(first.length, 10000)
  await assert.rejects(many.share.nextLanzouPage(), /过大/)
  assert.equal((await many.share.nextLanzouPage()).length, first.length)
})

test('Mobile and Feijipan share receipts reopen with their exact route, ID and explicit extraction code', async () => {
  const {shareReceipt}=build()
  for(const [url,id] of [['https://yun.139.com/shareweb/#/w/i/share','share'],
    ['https://caiyun.139.com/shareweb/#/w/i/s-2_A/','s-2_A'],['https://yun.139.com/shareweb/#/m/i?AbC9','AbC9']]) {
    const text=shareReceipt('c139','',7,{url,id,password:'Ax12'})
    const {share,calls}=browse(text,[
      {resultCode:0,data:{getOutLinkGeneralResp:{outLinkGeneral:[{passwd:'other'}]}}},
      {resultCode:0,data:{getOutLinkInfoResp:{coLst:[{coID:'file',coName:'demo',coSize:5}]}}}
    ])
    assert.equal((await share.list(''))[0].id,'file')
    assert.equal(calls[0].body.getOutLinkGeneralReq.linkID,id)
    assert.equal(calls[1].body.getOutLinkInfoReq.linkID,id)
    assert.equal(calls[1].body.getOutLinkInfoReq.passwd,'Ax12')
    assert.ok(calls.every(call=>!call.headers.Cookie && !call.headers.Authorization))
  }
  const text=shareReceipt('feijipan','Q3ab',7,{url:'https://www.feijipan.com/#/s/Share123'})
  const {share,calls}=browse(text,[{code:200,uuid:'fixture-1234'},{code:200,list:[]}])
  assert.deepEqual(await share.list(''),[])
  assert.equal(calls[1].url.searchParams.get('shareId'),'Share123')
  assert.equal(calls[1].url.searchParams.get('code'),'Q3ab')
})

test('Mobile copies with a single explicit extraction code preserve its priority over the server response',async()=>{
  for(const url of ['https://yun.139.com/shareweb/#/w/i/Mobile123?pwd=m123','https://caiyun.139.com/m/i?Mobile123&pass=m123']){
    const {share,calls}=browse(url,[
      {resultCode:0,data:{getOutLinkGeneralResp:{outLinkGeneral:[{passwd:'old1'}]}}},
      {resultCode:0,data:{getOutLinkInfoResp:{coLst:[]}}}
    ])
    assert.deepEqual(await share.list(''),[])
    assert.equal(calls[0].body.getOutLinkGeneralReq.linkID,'Mobile123')
    assert.equal(calls[1].body.getOutLinkInfoReq.passwd,'m123')
  }
})

test('Mobile and Feijipan reject ambiguous hash routes before any requests',async()=>{
  for(const url of ['https://yun.139.com/shareweb/#/w/i/share?linkID=other',
    'https://yun.139.com/shareweb/#/m/i?share&token=private','https://yun.139.com/private/#/w/i/share',
    'https://yun.139.com/m/i?share&token=private','https://yun.139.com/private/m/i?share',
    'https://www.feijipan.com/#/s/Share123?code=Ax12&token=private','https://www.feijipan.com/#/s/Share123#x',
    'https://api.feijipan.com/#/s/Share123','https://www.feijipan.com/help/#/s/Share123']){
    const {share,calls}=browse(url,[])
    await assert.rejects(share.list(''))
    assert.equal(calls.length,0,url)
  }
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
  for (const req of calls) assert.ok(req.headers['User-Agent'].includes('Chrome/' + req.url.searchParams.get('devVersion')))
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
  for(const errno of [403,'401',[],true]){
    await assert.rejects(browse(address,[{state:true,errno,data:{list:[{fid:'9',n:'test',s:1}]}}]).session.list(''))
  }
})

test('115 shares keep a download restriction separate from save permission and do not ask for credentials',async()=>{
  const address='https://115cdn.com/s/Abc123?password=Q2w3'
  const row={file_id:'42',file_name:'sample',file_size:'32'}
  for(const answer of [
    {state:true,can_download:0,data:{list:[row]}},
    {state:true,data:{allowDownload:false,list:[row]}},
    {state:true,data:{list:[{...row,disableDownload:1}]}},
    {state:true,data:{list:[{...row,s:13}]}},
    {state:true,data:{list:[{...row,file_size:'3.2e1'}]}}
  ]){
    const x=browse(address,[answer],'',async()=>assert.fail('login requested'))
    const [item]=await x.share.list('')
    assert.equal(item.downloadBlocked,true)
    assert.ok(!item.restoreBlocked)
    await assert.rejects(x.share.prepareDownload('',[item],false),/不允许下载/)
    assert.equal(x.calls.length,1)
    assert.equal(x.calls[0].headers.Cookie,undefined)
  }
})

test('Baidu only accepts the requested file, keeps anonymous listings anonymous and uses explicit grants, never transfers',async()=>{
  const row={fs_id:'9753100000123456789',server_filename:'photo.jpg',size:321,
    thumbs:{url3:'https://thumbnail.baidupcs.com/thumb',url2:'https://evil.invalid/file'}}
  const auth='BDUSS=mock; STOKEN=fixture; BDCLND=old; unrelated=ignore'
  const verify={errno:0,randsk:'key%2Btest'}
  const listing={errno:0,share_id:'9100',uk:'12345',list:[row]}
  const dlink='https://sample.baidupcs.com/photo.jpg'
  const {share,calls}=browse('https://pan.baidu.com/s/1test',[verify,listing,verify,
    {...listing,sign:'issued',timestamp:'111222333'}, {errno:0,list:[{...row,dlink}]},{http:200}],
    'ABcd',async()=>auth)
  const [initial]=await share.list('')
  assert.equal(initial.thumbnail,row.thumbs.url3)
  assert.equal(calls[0].headers.Cookie,undefined)
  assert.equal(calls[1].headers.Cookie,'BDCLND=key%2Btest')
  const job=share.fork()
  const [selected]=await job.prepareDownload('',[initial],false)
  const result=await job.direct(selected)
  assert.equal(result.url,dlink)
  assert.equal(calls[4].url.pathname,'/api/sharedownload')
  assert.equal(calls[4].url.searchParams.get('sign'),'issued')
  assert.equal(new URLSearchParams(calls[4].body).get('fid_list'),'['+row.fs_id+']')
  assert.equal(calls[4].headers.Cookie,'BDUSS=mock; STOKEN=fixture; BDCLND=key%2Btest')
  assert.equal(calls[5].method,'HEAD')
  assert.ok(calls.every(c=>!/transfer|save|filemetas/.test(c.url.pathname)))
  job.cancel()
  await assert.rejects(job.direct(selected),/已停止/)
})
test('Baidu share requires a login only when needed, checks switched accounts and stops without a provider link',async()=>{
  const row={fs_id:123,server_filename:'report.pdf',size:75}
  const listing={errno:0,list:[row]}
  const url='https://pan.baidu.com/s/1example'
  const guest=browse(url,[listing])
  const [initial]=await guest.share.list('')
  const job=guest.share.fork()
  await assert.rejects(job.prepareDownload('',[initial],false),/登录/)
  assert.equal(job.loginRequired,true)
  assert.equal(guest.calls.length,1)
  let account='BDUSS=demo'
  const current=browse(url,[listing],'',async()=>account)
  const [file]=await current.share.prepareDownload('',[initial],true)
  await assert.rejects(current.share.direct(file),/未提供直链/)
  assert.equal(current.share.loginRequired,false)
  account='BDUSS=changed'
  await assert.rejects(current.share.direct(file),/登录状态已变更/)
  assert.equal(current.calls.length,1)
  const direct=browse(url,[{errno:0,list:[{...row,dlink:'https://fixture.baidupcs.com/file'}]},{http:200}])
  const publicFiles=await direct.share.list('')
  const scan=direct.share.fork()
  const [publicFile]=await scan.prepareDownload('',publicFiles,false)
  const spec=await scan.direct(publicFile)
  assert.equal(spec.headers.Cookie,undefined)
  assert.equal(direct.calls[1].headers.Cookie,undefined)
  assert.equal(direct.calls.length,2)
})

test('Lanzou single files use only static form values and approved HTTPS redirects',async()=>{
  const page='<div class="n_box_3fn">Example &amp; 1.zip</div><div>大小：1.5 M</div>'+
    '<iframe name="download" src="/fn?ticket=fixture&amp;version=2"></iframe>'
  const frame='<script>var wp_sign="opaque-sign"; var ajaxdata="a&b+=?"; '+
    '$.ajax({url:"/ajaxm.php?file=42", data:{"action":"downprocess","sign":wp_sign,"websignkey":ajaxdata,'+
    '"signs":ajaxdata,"websign":"","kd":1,"ves":1}});</script>'
  const url='https://cdn.example/file?key=1&key=2'
  for (const host of ['author.lanzouu.com','wwanc.lanzouq.com']) {
    const {share,calls}=browse('https://'+host+'/iExample123',[
      page,page,frame,{zt:1,dom:'https://download.lanzouj.com',url:'ticket',inf:0},
      {http:302,headers:{location:[url]}},{http:200}
    ])
    const [file]=await share.list('')
    assert.deepEqual([file.id,file.name,file.bytes,file.exactBytes],['iExample123','Example & 1.zip',1572864,false])
    const spec=await share.fork().direct(file)
    assert.equal(spec.url,url)
    assert.equal(spec.headers.Cookie,undefined)
    assert.deepEqual(calls.map(c=>c.method),['GET','GET','GET','POST','HEAD','HEAD'])
    assert.equal(calls[2].url.searchParams.get('version'),'2')
    assert.equal(calls[3].url.href,'https://'+host+'/ajaxm.php?file=42')
    assert.deepEqual(Object.fromEntries(new URLSearchParams(calls[3].body)),{
      sign:'opaque-sign',signs:'a&b+=?',websignkey:'a&b+=?',websign:'',kd:'1',ves:'1',action:'downprocess'
    })
    assert.ok(calls.every(c=>!c.headers.Cookie))
  }
})

test('Lanzou refuses external frames, passcode collection, mismatched files and unsafe redirects',async()=>{
  const address='https://author.lanzouu.com/iExample123'
  const item={folder:false,id:'iExample123',name:'test.zip'}
  const frame='<iframe src="https://foreign.example/page"></iframe>'
  const page='<input type="password"><script>$.ajax({url:"/ajaxm.php?file=42",'+
    'data:{action:"downprocess",sign:"ticket"}});</script>'
  const good={zt:1,dom:'https://download.lanzouj.com',url:'ticket',inf:'test.zip'}
  for(const replies of [[frame],[page.replace('/ajaxm','https://foreign.example/ajaxm')],
    [page,{...good,dom:'https://foreign.example'}],[page,{...good,inf:'changed.zip'}],
    [page,good,{http:302,headers:{Location:'https://127.0.0.1/secret'}}],
    [page,good,{http:200,headers:{'content-type':'text/html'}}]]){
    const {share,calls}=browse(address,replies,'code')
    await assert.rejects(share.direct(item),/蓝奏|文件名/)
    assert.ok(calls.every(c=>['author.lanzouu.com','download.lanzouj.com'].includes(c.url.hostname)))
  }
})

test('Baidu rechecks a public link with the signed-in session and reports only explicit login expiry',async()=>{
  const row={fs_id:45,server_filename:'photo.jpg',size:25,dlink:'https://sample.baidupcs.com/photo'}
  const listing={errno:0,list:[row]}
  const link='https://pan.baidu.com/s/1example'
  const signed=browse(link,[listing,listing,{http:200}],'',async()=>'BDUSS=fixture')
  const files=await signed.share.list('')
  const job=signed.share.fork()
  const [selected]=await job.prepareDownload('',files,false)
  await job.direct(selected)
  assert.equal(signed.calls[0].headers.Cookie,undefined)
  assert.equal(signed.calls[2].headers.Cookie,'BDUSS=fixture')
  const expired=browse(link,[{errno:-6}],'code',async()=>'BDUSS=expired')
  await assert.rejects(expired.share.prepareDownload('',files,false),/登录已过期/)
  assert.equal(expired.share.loginRequired,true)
})

const baiduUrl='https://pan.baidu.com/s/1sample'
const baiduBin={fs_id:123,server_filename:'sample.bin',isdir:0,size:5}
const baiduFolder={fs_id:122,server_filename:'docs',isdir:1,path:'/docs'}
const baiduOriginalRow={...baiduBin,dlink:'https://dl.baidupcs.com/original'}
const baiduList=(...list)=>({errno:0,uk:'77',share_id:'88',sign:'issued',timestamp:'123456',list})
const baiduAccount=async()=>'BDUSS=example'
test('Baidu refuses disallowed page, row and later-page originals before account fallback',async()=>{
  const page=Array.from({length:100},(_,i)=>({...baiduOriginalRow,fs_id:123+i}))
  for(const replies of [
    [{...baiduList(baiduOriginalRow),can_download:false}],
    [baiduList({...baiduOriginalRow,disableDownload:true})],
    [baiduList(...page),{...baiduList(),allow_download:0}]
  ]) {
    const {share,calls}=browse(baiduUrl,replies)
    const [row]=await share.list('')
    assert.equal(row.download,'')
    assert.equal(row.downloadBlocked,true)
    await assert.rejects(share.direct(row),/权限|不允许/)
    assert.equal(share.loginRequired,false)
    assert.ok(calls.every(req=>req.method==='GET'))
  }
  const q=browse(baiduUrl,[baiduList(baiduBin)])
  assert.ok(!(await q.share.list(''))[0].downloadBlocked)
})

test('Baidu signed replies must belong to the same allowed file, share and owner',async()=>{
  const initial={id:'123',name:'sample.bin',folder:false,bytes:5,download:''}
  for (const receipt of [
    {...baiduList(baiduOriginalRow),disable_download:1},
    {...baiduList(baiduOriginalRow),uk:'other'},
    {...baiduList(baiduOriginalRow),share_id:'other'},
    baiduList({...baiduOriginalRow,allow_download:0}),
    baiduList({...baiduOriginalRow,server_filename:'other.bin'}),
    baiduList({...baiduOriginalRow,isdir:1}),
    baiduList({...baiduOriginalRow,errno:401}),
    baiduList({...baiduOriginalRow,dlink:'https://pan.baidu.com/share/verify'}),
    baiduList({...baiduOriginalRow,dlink:'https://thumbnail.baidupcs.com/image'}),
    baiduList({...baiduOriginalRow,dlink:'https://dl.baidupcs.com/file?method=preview'})
  ]) {
    const {share,calls}=browse(baiduUrl,[baiduList(baiduBin),receipt,{http:200}],'',baiduAccount)
    const [row]=await share.prepareDownload('',[initial],true)
    await assert.rejects(share.direct(row))
    assert.equal(calls.length,2)
    assert.equal(calls[1].url.pathname,'/api/sharedownload')
  }
})

test('Baidu selections cannot mint a guest grant or substitute a file after approval',async()=>{
  const q=browse(baiduUrl,[baiduList(baiduOriginalRow),{http:200}])
  const [row]=await q.share.list('')
  await assert.rejects(q.share.direct({...row,download:'https://dl.baidupcs.com/unrelated'}))
  await assert.rejects(q.share.fork().direct({...row,id:'999'}))
  assert.equal(q.calls.length,1)
  const s=browse(baiduUrl,[baiduList(baiduOriginalRow),baiduList(baiduOriginalRow),{http:200}],'',baiduAccount)
  const [fresh]=await s.share.prepareDownload('',[row],false)
  fresh.id='999'
  await assert.rejects(s.share.direct(fresh))
  assert.equal(s.calls.length,1)
})

test('Baidu selection checks the parent chain and folder traversal retains valid sibling grants',async()=>{
  const blocked={...baiduFolder,disable_download:1}
  const q=browse(baiduUrl,[baiduList(blocked),baiduList(baiduOriginalRow)])
  const [dir]=await q.session.list('')
  assert.equal(dir.downloadBlocked,true)
  const [leaf]=await q.session.list(dir.id)
  assert.equal(leaf.downloadBlocked,true)
  assert.equal(leaf.download,'')
  const valid=browse(baiduUrl,[baiduList(baiduFolder,baiduOriginalRow),baiduList({...baiduOriginalRow,fs_id:125}),
    {http:200},{http:200}],'',baiduAccount)
  const [folder,sibling]=await valid.share.list('')
  const [child]=await valid.share.list(folder.id)
  assert.equal((await valid.share.direct(child)).url,baiduOriginalRow.dlink)
  assert.equal((await valid.share.direct(sibling)).url,baiduOriginalRow.dlink)
  for(const current of [blocked,{...baiduFolder,path:'/other',server_filename:'other'},{...baiduFolder,fs_id:999}]){
    const changed=browse(baiduUrl,[baiduList(current),baiduList({...baiduOriginalRow,fs_id:125})],'',baiduAccount)
    await assert.rejects(changed.share.prepareDownload(folder.id,[child],false,[folder]),/权限|不允许|变化/)
    assert.equal(changed.calls.length,1)
  }
})

test('Baidu never queues captcha or preview responses as files on a signed CDN origin',async()=>{
  for(const head of [
    {http:302,headers:{location:'https://pan.baidu.com/captcha/image'}},
    {http:302,headers:{location:'https://dl.baidupcs.com/%2576erify'}},
    {http:200,headers:{'Content-Type':'text/html; charset=UTF-8'}},
    {http:200,headers:{'Content-Type':'application/json'}},
    {http:200,headers:{'Content-Length':['5','7']}}
  ]){
    const {share,calls}=browse(baiduUrl,[baiduList(baiduOriginalRow),head,{http:200}])
    const [row]=await share.list('')
    await assert.rejects(share.direct(row))
    assert.equal(calls.length,2)
  }
})

test('Baidu checks identity between passcode verification, listing, ticket and each CDN redirect',async()=>{
  const selected={id:'123',name:'sample.bin',folder:false,bytes:5,download:''}
  for(const at of ['verify','ticket','redirect']){
    let current='BDUSS=first'
    const swap=(step,response)=>()=>{if(step===at)current='BDUSS=second';return response}
    const q=browse(baiduUrl,[swap('verify',{errno:0,randsk:'synthetic'}),baiduList(baiduBin),
      swap('ticket',baiduList(baiduOriginalRow)),swap('redirect',{http:302,headers:{Location:'https://dl.baidupcs.com/object'}}),
      {http:200}],'ABcd',async()=>current)
    await assert.rejects(async()=>{
      const [row]=await q.share.prepareDownload('',[selected],false)
      await q.share.direct(row)
    },/登录状态已变更/)
    assert.equal(q.calls.length,{verify:1,ticket:3,redirect:4}[at])
  }
})

test('Baidu nested recursion uses the correct scoped ticket for each parent in one batch',async()=>{
  const initial={id:'123',name:'sample.bin',folder:false,bytes:5,download:''}
  const root={...baiduList(baiduFolder,baiduBin),sign:'parent-sign'}
  const child={...baiduList({...baiduBin,fs_id:124}),sign:'child-sign'}
  const q=browse(baiduUrl,[{errno:0,randsk:'parent'},root,{errno:0,randsk:'child'},child,
    baiduList({...baiduOriginalRow,fs_id:124}),{http:200},baiduList(baiduOriginalRow),{http:200}],'ABcd',baiduAccount)
  const [folder,other]=await q.share.prepareDownload('',[{id:'/docs',name:'docs',folder:true,bytes:0,download:''},initial],false)
  const [leaf]=await q.share.list(folder.id)
  await q.share.direct(leaf)
  await q.share.direct(other)
  for (const [i,key] of [[4,'child'],[6,'parent']]) {
    assert.equal(q.calls[i].url.searchParams.get('sign'),key+'-sign')
    assert.equal(q.calls[i].headers.Cookie,'BDUSS=example; BDCLND='+key)
    assert.equal(q.calls[i+1].headers.Cookie,q.calls[i].headers.Cookie)
  }
})

test('Baidu rejects contradictory file membership, propagates login expiry, and preserves escaped originals',async()=>{
  for (const row of [{...baiduOriginalRow,share_id:99},{...baiduOriginalRow,path:'/other.txt'}]) {
    const q=browse(baiduUrl,[baiduList(row)])
    await assert.rejects(q.share.list(''),/变化/)
  }
  const account=browse(baiduUrl,[baiduList({...baiduBin,errno:-6})],'',baiduAccount)
  await assert.rejects(account.share.prepareDownload('',[{id:'123',name:'sample.bin',folder:false,bytes:5}],false),/登录已过期/)
  assert.equal(account.share.loginRequired,true)
  const escaped=baiduOriginalRow.dlink+'?filename=100%25.bin'
  const q=browse(baiduUrl,[baiduList({...baiduOriginalRow,dlink:escaped}),{http:200}])
  const [file]=await q.share.list('')
  assert.equal((await q.share.direct(file)).url,escaped)
})

const weiyunPage = (value, command='WeiyunShareView')=>({
  ret:0, data:{rsp_header:{retcode:0},rsp_body:{RspMsg_body:{['.weiyun.'+command+'MsgRsp_body']:value}}}
})

test('Weiyun uses a guest share RPC, preserves directory keys, never forwards account cookies',async()=>{
  const id='ExampleShare'
  const link='https://share.weiyun.com/s/'+id+'?pwd=PP1122'
  const landing={cookies:[{name:'wyctoken',value:'23123'},{name:'p_skey',value:'unsafe'}]}
  const root={share_key:id,dir_list:[{dir_key:'sub_01',dir_name:'照片'}],
    file_list:[{file_id:'pic123',file_name:'x.jpg',file_size:'25',abstract_url:'https://img.weiyun.com/thumb',
      download_url:'https://share.weiyun.com/download/ticket'}]}
  const next={file_list:[{file_id:'f2',filename:'test.jpg',file_size:25,download_url:'https://cdn.example/file'}],
    total_count:2}
  const last={file_list:[{file_id:'f3',filename:'another.mp4',file_size:321,
    download_url:'https://share.weiyun.com/file',cookie_name:'secret'}],total_count:2}
  const {share,calls}=browse(link,[landing,weiyunPage(root),landing,
    weiyunPage(next,'WeiyunShareDirList'),weiyunPage(last,'WeiyunShareDirList')],'',async()=>assert.fail('accessed personal login'))
  const [folder,file]=await share.list('')
  assert.deepEqual([folder.id,folder.name,folder.folder],['sub_01','照片',true])
  assert.deepEqual([file.name,file.bytes,file.thumbnail,file.download],['x.jpg',25,root.file_list[0].abstract_url,
    root.file_list[0].download_url])
  const sub=await share.list(folder.id)
  assert.deepEqual(sub.map(item=>[item.name,item.download]),[['test.jpg',''],['another.mp4','']])
  assert.deepEqual(calls.map(c=>c.method),['GET','POST','GET','POST','POST'])
  assert.ok(calls.every(c=>c.url.origin==='https://share.weiyun.com' && !c.url.searchParams.has('pwd')))
  for(const index of [1,3,4]){
    const call=calls[index]
    assert.equal(call.headers.Cookie,'wyctoken=23123')
    assert.equal(call.url.searchParams.get('g_tk'),'23123')
    const name=index===1?'WeiyunShareView':'WeiyunShareDirList'
    assert.equal(call.url.pathname,'/webapp/json/weiyunShareNoLogin/'+name)
    const inner=JSON.parse(call.body.req_body).ReqMsg_body['.weiyun.'+name+'MsgReq_body']
    assert.equal(JSON.parse(call.body.req_header).cmd,index===1?12002:12031)
    assert.equal(inner.share_key,id)
    assert.equal(inner.share_pwd,'PP1122')
    if(index!==1) assert.deepEqual([inner.start,inner.dir_key],[index-3,folder.id])
  }
})

test('Weiyun rejects unrelated account URLs, invalid confirmation, changed share and repeated pages',async()=>{
  const other=browse('https://www.weiyun.com/disk',[])
  await assert.rejects(other.session.list(''),/完整分享/)
  assert.equal(other.calls.length,0)
  const link='https://share.weiyun.com/ShareExample'
  const truncated=weiyunPage({file_list:[{file_id:'f2',file_name:'first'}],has_more:true})
  const unverified=weiyunPage({file_list:[],need_pwd:1})
  const rejected=browse(link,[{},unverified])
  await assert.rejects(rejected.session.list(''),/提取码/)
  assert.equal(rejected.calls[1].headers.Cookie,undefined)
  const page=weiyunPage({file_list:[{file_id:'f2',filename:'first'}],has_more:true},'WeiyunShareDirList')
  await assert.rejects(browse(link,[{},truncated,page,page]).session.list(''),/重复/)
  await assert.rejects(browse(link,[{},weiyunPage({file_list:[],share_key:'other'})]).session.list(''),/不完整/)
  const bad=browse(link,[])
  await assert.rejects(bad.session.list('../private'))
  assert.equal(bad.calls.length,0)
})

test('ILanzou share uses only the guest listing and its own timestamp, KiB sizes and folder pages',async()=>{
  const link='https://www.ilanzou.com/#/s/AbcD-1?code=Test'
  const root={code:200,list:[{fileList:[{fileType:2,folderName:'sub',folderId:42}]}]}
  const item={fileType:1,fileName:'movie.mkv',fileId:34,fileSize:'1.75',thumbnail:'https://static.ilanzou.com/thumb'}
  const file1={...item,downloadUrl:'https://download.ilanzou.com/file?ticket=test'}
  const file2={...item,fileName:'other.bin',fileId:35,downloadUrl:'https://apis.ilanzou.com/private?appToken=invalid'}
  const {share,calls}=browse(link,[root,root,{code:200,totalPage:2,list:[file1]},
    {code:200,totalPage:2,list:[{fileList:[file2]}]}])
  const [folder]=await share.list('')
  assert.deepEqual([folder.id,folder.name,folder.folder],['42','sub',true])
  const rows=await share.list(folder.id)
  assert.deepEqual(rows.map(f=>[f.id,f.bytes,f.exactBytes,f.download]),[
    ['34',1792,false,file1.downloadUrl],['35',1792,false,'']])
  assert.equal(rows[0].thumbnail,item.thumbnail)
  assert.ok(calls.every(c=>c.url.origin==='https://api.ilanzou.com' && c.method==='POST' &&
    c.url.searchParams.get('shareId')==='AbcD-1' && c.url.searchParams.get('code')==='Test' &&
    c.url.searchParams.get('timestamp')==='premium-time' && !c.headers.Cookie && !c.headers.Authorization))
  assert.deepEqual(calls.map(c=>[c.url.pathname,c.url.searchParams.get('offset'),c.url.searchParams.get('folderId')]),[
    ['/unproved/recommend/list','1',null],['/unproved/recommend/list','1',null],
    ['/unproved/share/list','1','42'],['/unproved/share/list','2','42']])
})

test('ILanzou rejects unknown root, missing access, repeated pages and invalid folder IDs',async()=>{
  const address='https://www.ilanzou.com/s/ABCd'
  const empty=browse('https://www.ilanzou.com/main',[])
  await assert.rejects(empty.share.list(''),/分享地址/)
  assert.equal(empty.calls.length,0)
  const invalid=browse(address,[])
  await assert.rejects(invalid.share.list('../folder'))
  assert.equal(invalid.calls.length,0)
  await assert.rejects(browse(address,[{code:403,list:[]}]).session.list(''),/验证/)
  const row={code:200,totalPage:2,list:[{fileId:23,fileType:1,fileName:'x'}]}
  await assert.rejects(browse(address,[row,row]).session.list(''),/重复/)
})

test('PikPak retains nested ancestry, checks cursors and uses explicit file links only',async()=>{
  const link='https://mypikpak.net/s/TEST_ID?pass_code=xy8Z'
  const opening={pass_code_token:'grant&1',share_status:'OK'}
  const v1={id:'v1',kind:'drive#file',name:'demo.mov',size:'16',thumbnail_link:'https://thumb.mypikpak.com/item'}
  const file={...v1,links:{'application/octet-stream':{url:'https://cdn.mypikpak.net/file?sig=1'}}}
  const other={...v1,id:'v2',name:'readme',web_content_link:'https://www.mypikpak.com.evil.invalid/data'}
  const {share,calls}=browse(link,[opening,
    {files:[{id:'cd',name:'child',kind:'drive#folder'},file],next_page_token:'page&2'},
    {files:[other],share_status:'OK'}])
  const rows=await share.list('root/ab')
  assert.deepEqual(rows.map(f=>[f.id,f.download]),[['root/ab/cd',''],['v1','https://cdn.mypikpak.net/file?sig=1'],['v2','']])
  assert.equal(rows[1].thumbnail,v1.thumbnail_link)
  assert.equal(calls[0].url.searchParams.get('pass_code'),'xy8Z')
  assert.ok(calls.every(c=>c.method==='GET' && c.url.origin==='https://api-drive.mypikpak.com' &&
    !c.headers.Cookie && !c.headers.Authorization && c.headers['X-Client-Id']))
  assert.ok(calls.slice(1).every(c=>c.url.searchParams.get('parent_id')==='ab' &&
    c.url.searchParams.get('pass_code_token')==='grant&1' && !c.url.searchParams.has('pass_code')))
  assert.equal(calls[2].url.searchParams.get('page_token'),'page&2')
  const page={files:[],next_page_token:'same'}
  await assert.rejects(browse(link,[opening,page,page]).session.list(''),/完整目录/)
  await assert.rejects(browse(link,[{share_status:'PASS_CODE_ERROR'}]).session.list(''),/提取码错误/)
  await assert.rejects(browse(link,[opening,{share_status:'DELETED'}]).session.list(''),/失效/)
  const bad=browse(link,[])
  await assert.rejects(bad.share.list('root/root'),/路径/)
  assert.equal(bad.calls.length,0)
})

test('save permissions for seven providers are derived only from the fresh share response',async()=>{
  const base={id:'9',folder:false,name:'demo',bytes:5,download:''}
  const samples=[
    ['https://115cdn.com/s/Test',[{state:true,data:{list:[{fid:'9',n:'demo',s:5}]}}],'Test'],
    ['https://www.123pan.com/s/Test',[{code:0,data:{InfoList:[{FileId:'9',FileName:'demo',Type:0,Size:5,
      S3KeyFlag:'bucket',Etag:'hash',StorageNode:'shard'}]}}],'Test'],
    ['https://cloud.189.cn/t/Test',[{fileId:'10',isFolder:1,shareType:3},{shareId:'992'},
      {fileListAO:{count:1,fileList:[{id:'9',name:'demo',size:'5'}]}}],'992'],
    ['https://www.guangyapan.com/s/Test',[{data:{accessToken:'fresh'}},
      {data:{files:[{fileId:9,fileName:'demo',resType:'1',fileSize:5}]}}],'Test','fresh'],
    ['https://yun.139.com/w/i/Test',[{resultCode:0,data:{getOutLinkGeneralResp:{outLinkGeneral:[{}]}}},
      {resultCode:0,data:{getOutLinkInfoResp:{caLst:[],coLst:[{coID:'9',coName:'demo',coSize:5}]}}}],'Test'],
    ['https://www.feijipan.com/s/Test',[{code:200,uuid:'fixture-1234'},
      {code:200,totalPage:1,list:[{fileType:1,fileId:9,fileName:'demo',fileSize:5/1024}]}],'Test'],
    ['https://pan.baidu.com/s/1Test',[{errno:0,randsk:'page%2Btoken'},
      {errno:0,uk:'123',share_id:'456',list:[{fs_id:'9',path:'/demo',server_filename:'demo',size:5,isdir:0}]}],'456','page+token']
  ]
  for(const [url,replies,id,token=''] of samples){
    const {share}=browse(url,replies,'Ab12',async()=>'BDUSS=mock-only')
    const request=await share.prepareRestore([base],[],()=>true)
    assert.equal(request.shareId,id,url)
    assert.equal(request.token,token,url)
    assert.equal(request.code,'Ab12')
    if(request.platform==='baidu'){
      assert.equal(request.owner,'123')
      assert.equal(request.details[0].fsId,'9')
    }
    if(request.platform==='pan123') assert.deepEqual(request.details,[{id:'9',folder:false,s3:'bucket',etag:'hash',storage:'shard'}])
    assert.deepEqual(request.ancestors,[])
    share.cancel()
    await assert.rejects(share.prepareRestore([base],[],()=>true))
  }
})

test('123 manual saves reselect both kinds by ID from the fresh page and honor denials or conflicting metadata',async()=>{
  const url='https://www.123pan.com/s/Test'
  const file={FileId:'9',FileName:'one',Type:0,Size:5,S3KeyFlag:'file-node'}
  const folder={FileId:'9',FileName:'two',Type:1,S3KeyFlag:'folder-node'}
  const selected=[{id:'9',name:'two',folder:true,bytes:0},{id:'9',name:'one',folder:false,bytes:5}]
  const open=(patch={},flags={})=>browse(url,[{code:0,data:{InfoList:{list:[{...file,...patch},folder],...flags}}}]).share
  const r=await open({CanDownload:false}).prepareRestore(selected,[],()=>true)
  assert.deepEqual(r.details.map(d=>[d.id,d.folder,d.s3]),[['9',true,'folder-node'],['9',false,'file-node']])
  for(const patch of [{type:1},{FileId:10},{fileId:'10'},{ParentFileId:'7'},{CanTransfer:false},{s3KeyFlag:'wrong-node'}]){
    await assert.rejects(open(patch).prepareRestore(selected,[],()=>true))
  }
  await assert.rejects(open({},{CanSave:false}).prepareRestore(selected,[],()=>true))
})

test('PikPak reconstructs the entire path and removes UI-only path prefixes for a selected directory',async()=>{
  const folder=id=>({kind:'drive#folder',id,name:id})
  const replies=['a','b','c'].flatMap(id=>[{pass_code_token:'at-'+id},{files:[folder(id)]}])
  const {share}=browse('https://mypikpak.com/s/Test',replies)
  const item=(id,name)=>({id,name,folder:true,bytes:0})
  const r=await share.prepareRestore([item('a/b/c','c')],[item('a','a'),item('a/b','b')],()=>true)
  assert.deepEqual(r.ancestors,['a','b'])
  assert.equal(r.parent,'b')
  assert.equal(r.items[0].id,'c')
  assert.equal(r.token,'at-c')
})

const personalRow={...baiduBin,path:'/private/sample.bin',fs_id:'9007199254741003'}
const unsigned=(...list)=>({errno:0,uk:'9007199254741005',share_id:'88',list})
const ownerProfile={errno:0,uk:unsigned().uk}
const personalMeta={...personalRow,dlink:'https://dl.baidupcs.com/original'}
async function selectOriginal(replies,listing=unsigned(personalRow),cookie=baiduAccount) {
  const q=browse(baiduUrl,[listing,listing,...replies],'',cookie)
  const initial=await q.share.list('')
  q.share=q.share.fork()
  const [selected]=await q.share.prepareDownload('',initial,false)
  return {...q,selected}
}

test('Baidu own unsigned share verifies uinfo and the exact original without sending a write or a share secret',async()=>{
  const q=await selectOriginal([ownerProfile,{errno:0,info:[personalMeta]},{headers:{'content-length':'5'}}])
  const result=await q.share.direct(q.selected)
  assert.equal(result.url,personalMeta.dlink)
  assert.equal(result.bytes,5)
  assert.deepEqual(q.calls.map(c=>c.url.pathname),['/rest/2.0/xpan/share','/rest/2.0/xpan/share',
    '/rest/2.0/xpan/nas','/api/filemetas','/original'])
  assert.equal(q.calls[2].url.searchParams.get('method'),'uinfo')
  assert.deepEqual(JSON.parse(q.calls[3].url.searchParams.get('fsids')),[personalRow.fs_id])
  assert.ok(q.calls.every(c=>['GET','HEAD'].includes(c.method)))
  assert.equal(q.calls[0].headers.Cookie,undefined)
  assert.equal(q.calls[4].method,'HEAD')
  assert.equal(q.calls[4].headers.Cookie,await baiduAccount())
  assert.equal(JSON.stringify(q.selected).includes('/private'),false)
})

test('unsigned Baidu shares never pass another owner, a stale path, ambiguous files or a denial as a personal download',async()=>{
  for(const profile of [{errno:0,uk:'777'},{errno:0},{...ownerProfile,success:false}]) {
    const q=await selectOriginal([profile])
    await assert.rejects(q.share.direct(q.selected),/未提供直链/)
    assert.equal(q.calls.length,3)
  }
  for(const change of [{path:'/other/sample.bin'},{path:undefined},{isdir:1},{isdir:undefined},{uk:'1'},
    {size:undefined},{size:7},{fs_id:'3'},{server_filename:'other'},{can_download:false}]) {
    const q=await selectOriginal([ownerProfile,{errno:0,info:[{...personalMeta,...change}]}])
    await assert.rejects(q.share.direct(q.selected),/已变化|不允许/)
    assert.equal(q.calls.length,4)
  }
  for(const change of [{path:undefined},{isdir:undefined},{size:undefined},{dlink:'https://preview.baidu.com/sample'}]){
    const q=await selectOriginal([],unsigned({...personalRow,...change}))
    await assert.rejects(q.share.direct(q.selected),/未提供直链/)
    assert.equal(q.calls.length,2)
  }
  await assert.rejects(selectOriginal([],unsigned(personalRow,{...personalRow,fs_id:'555'})),/变化/)
  await assert.rejects(selectOriginal([],unsigned({...personalRow,disable_download:1})),/不允许下载/)
  const refused=await selectOriginal([{errno:404}],baiduList(personalRow))
  await assert.rejects(refused.share.direct(refused.selected))
  assert.equal(refused.calls.at(-1).url.pathname,'/api/sharedownload')
  assert.equal(refused.calls.length,3)
})

test('leaving or changing accounts during Baidu ownership lookup stops before personal metadata',async()=>{
  for(const close of [false,true]){
    let active='BDUSS=example',q
    q=await selectOriginal([()=>{if(close) q.share.cancel(); else active='BDUSS=changed'; return ownerProfile}],
      unsigned(personalRow),async()=>active)
    await assert.rejects(q.share.direct(q.selected),/已改变|已变更|已停止/)
    assert.equal(q.calls.length,3)
  }
})

test('ILanzou keeps browser headers on a public original and a root denial revokes a nested grant',async()=>{
  const address='https://www.ilanzou.com/s/ABCd'
  const original={fileId:7,fileType:1,fileName:'x',fileSize:7,downloadUrl:'https://cdn.ilanzou.com/content'}
  const root={code:200,list:[{fileType:2,folderName:'dir',folderId:11,allowDownload:false}]}
  const {share:session}=browse(address,[{code:200,list:[original]},root,{code:200,list:[original]}])
  const [item]=await session.list('')
  const ticket=session.publicDownload(item)
  assert.equal(ticket.headers.Origin,'https://www.ilanzou.com')
  assert.equal(ticket.headers.Cookie,undefined)
  const [denied]=await session.list('11')
  assert.equal(denied.download,'')
  assert.equal(denied.downloadBlocked,true)
})

test('Tianyi and Wopan separate temporary transfer revisions from stable bookmark identity',async()=>{
  for(const platform of ['tianyi','wopan']){
    const issue=async (salt,shareId='992',fid='example')=>{
      const parsed=platform==='wopan'?browse('https://pan.wo.cn/?shareId='+shareId+'&shareCode=pass',[
        {STATUS:'200',RSP:{RSP_CODE:'0000',DATA:[{id:'42',name:'folder',type:0},{type:1,id:'5',name:'a',size:5,fid}]}}
      ]):browse('https://cloud.189.cn/t/reopen',[{fileId:'10',isFolder:1,shareType:3},{shareId},{
        fileListAO:{count:2, folderList:[{id:'42',name:'folder'}],fileList:[{id:'5',name:'a',size:'5'}]}
      }],'CODE')
      parsed.session.constructor.revisionSalt=salt
      return parsed.session.list('')
    }
    const first=await issue('first'),fresh=await issue('second'),other=await issue('second','991')
    for(const [i,row] of first.entries()){
      assert.match(row.bookmarkRevision,/^[a-f0-9]{64}$/)
      assert.notEqual(row.contentRevision,fresh[i].contentRevision)
      assert.equal(row.bookmarkRevision,fresh[i].bookmarkRevision)
      assert.notEqual(row.bookmarkRevision,other[i].bookmarkRevision)
    }
    if(platform==='wopan')assert.notEqual(first[1].bookmarkRevision,(await issue('second','992','new-fid'))[1].bookmarkRevision)
  }
})
