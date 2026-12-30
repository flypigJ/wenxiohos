// The private API issues the ticket. The download node gets only its public
// client headers, never the API account, cookie or verification fields.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { createHash } from 'node:crypto'
import { driveFixture, loadDrive } from './support/drive.mjs'

const crypto = { createMd(algorithm) {
  const hash = createHash(algorithm)
  return { async update(v) { hash.update(v.data) }, async digest() { return { data: hash.digest() } } }
} }
const { DriveV1, Guangya, Mobile } = loadDrive(['drives/Session.ets', 'drives/DriveV1.ts',
  'drives/Guangya.ts', 'drives/Mobile.ets'], ['DriveV1', 'Guangya', 'Mobile'], { crypto })
const item = Object.freeze({ id: 'doc1', name: 'sample.txt', folder: false, bytes: 987, download: '' })
const url = 'https://cdn.example/data?sign=a%2Bb&part=1&part=2'

test('A directory denial on an item or a later page prevents requesting that original', async () => {
  const denial = { canDownload: false }
  for (const level of ['row', 'page']) {
    const flag = level === 'row' ? denial : {}
    const outer = level === 'page' ? denial : {}
    const v1 = [{ files: [{ ...item, kind: 'drive#file', size: 987, ...flag }], next_page_token: 'more' },
      { files: [], ...outer }]
    for (const [Type, platform, replies, login] of [
      [DriveV1, 'xunlei', v1.slice()], [DriveV1, 'pikpak', v1.slice()],
      [Guangya, 'guangya', [{ code: 0, data: { total: 2, list: [{ fileId: item.id, fileName: item.name, ...flag }] } },
        { code: 0, data: { total: 2, list: [{ fileId: 'second', fileName: 'another' }] }, ...outer }]],
      [Mobile, 'c139', [{ resultCode: '0', data: { items: [{ fileId: item.id, name: item.name, ...flag }], nextPageCursor: 'more' } },
        { resultCode: '0', data: { items: [] }, ...outer }], { cookie: true, access: 'authorization=Example' }]
    ]) {
      const { drive, calls } = driveFixture(Type, platform, replies, login)
      const [file] = await drive.list('0')
      assert.equal(file.downloadBlocked, true, platform + ' ' + level)
      await assert.rejects(drive.direct(file))
      assert.equal(calls.length, 2)
    }
  }
})

test('Only confirmed Mobile and Guangya session failures require re-login during signed reads', async () => {
  const access = 'authorization=' + encodeURIComponent('Basic ' + Buffer.from('pc:13800000000:test').toString('base64'))
  const rejected = error => !/登录已过期/.test(error.message)
  for (const reply of [{code:401},{code:'401'},{error:'unauthenticated'},{code:403},{code:207},{error:'captcha_required'}]) {
    const { drive } = driveFixture(Guangya, 'guangya', [reply])
    await assert.rejects(drive.direct(item), String(reply.code) === '401' || reply.error === 'unauthenticated' ? /登录已过期/ : rejected)
  }
  for (const resultCode of [401,'401','200000401','04510001','403',429,'04000001']) {
    const {drive} = driveFixture(Mobile,'c139',[{resultCode}],{cookie:true,access})
    await assert.rejects(drive.direct(item), ['403','429','04000001'].includes(String(resultCode)) ? rejected : /登录已过期/)
  }
})

test('Mobile retries only unavailable quota detail on the second official capacity endpoint', async () => {
  const auth = 'Basic ' + Buffer.from('pc:fixture:user').toString('base64')
  const login = {platform:'c139', cookie:true, access:'authorization=' + encodeURIComponent(auth) +
    '; ud_id=fixture%2Fdomain; skey=fixture%2Bkey%3D'}
  function quota(statusCode, payload, switchAccount = false) {
    const calls = []
    let current = true
    const api = loadDrive(['drives/Session.ets','drives/Transport.ets','drives/Mobile.ets'], ['DriveTransport','Mobile'], {
      crypto, AccountStore: {valid:()=>current, confirm:async()=>current},
      rcp:{ Request:class { constructor(url, method, headers, body) {Object.assign(this,{url,method,headers,body})} },
        createSession:() => ({close(){},async fetch(req){
          calls.push(req)
          if (switchAccount) current = false
          return calls.length === 1 ? {statusCode,toString:()=>JSON.stringify(payload)}
            : {statusCode:200,toString:()=>JSON.stringify({code:'0000',data:{diskSize:200,freeDiskSize:50}})}
        }}) }
    })
    const transport = new api.DriveTransport(login)
    const drive = new api.Mobile(login,transport)
    return { drive,calls }
  }
  for (const [status, first] of [[503,{code:'04000013'}],[200,{success:true,data:{diskSize:100}}]]) {
    const {drive,calls} = quota(status,first)
    assert.deepEqual(await drive.capacity(),{used:150*1048576,total:200*1048576})
    assert.deepEqual(calls.map(c=>c.url),['quota/detail','getPersonalDiskInfo'].map(p=>'https://user-njs.yun.139.com/user/disk/'+p))
    for (const req of calls) {
      assert.equal(req.method,'POST')
      assert.deepEqual(JSON.parse(req.body),{userDomainId:'fixture/domain'})
      assert.equal(req.headers.Authorization,auth)
      assert.equal(req.headers['mcloud-skey'],'fixture+key=')
    }
  }
  for (const [status,first,stale] of [[401,{}],[403,{}],[429,{}],[503,{code:'04000013'},true],
    [503,{code:'04000013',resultCode:'401'}],[503,{code:'other'}],[200,{resultCode:'1010010002'}],[200,{code:'04000005'}]]) {
    const {drive,calls} = quota(status,first,stale)
    await assert.rejects(drive.capacity())
    assert.equal(calls.length,1)
  }
})

test('PikPak checks the private GCID again when a download response repeats the hash',async()=>{
  const hash='a1'.repeat(20)
  const list={files:[{...item,kind:'drive#file',size:987,hash:hash.toUpperCase()}]}
  for(const directHash of [hash,undefined,'b'.repeat(40),'a'.repeat(32),{md5:'a'.repeat(32)}]){
    const {drive}=driveFixture(DriveV1,'pikpak',[list,{id:item.id,hash:directHash,web_content_link:url}])
    const [row]=await drive.list('0')
    assert.equal(row.contentRevision,'gcid:'+hash)
    assert.equal(row.md5,undefined)
    if(directHash===hash||directHash===undefined)assert.equal(await drive.direct(row),url)
    else await assert.rejects(drive.direct(row),/变化/)
  }
  const links={'application/octet-stream':{url,hash:'b'.repeat(40)}}
  const {drive}=driveFixture(DriveV1,'pikpak',[list,{id:item.id,hash,links}])
  const [row]=await drive.list('0')
  await assert.rejects(drive.direct(row),/变化/)
})

for (const platform of ['xunlei', 'pikpak']) {
  test(platform + ' chooses an original ticket and keeps the account out of its CDN headers', async () => {
    const xunlei = platform === 'xunlei'
    const fixture = result => driveFixture(DriveV1, platform, [result], { verification: 'challenge' })
    const link = { links: { 'application/octet-stream': { url } }, web_content_link: 'https://cdn.example/other' }
    for (const body of [link, { id: item.id, size: '987', web_content_link: url }]) {
      const { drive, calls } = fixture(body)
      assert.equal(await drive.direct(item), url)
      assert.equal(calls[0].url.pathname, '/drive/v1/files/doc1')
      assert.equal(calls[0].params.get('thumbnail_size'), xunlei ? 'SIZE_LARGE' : 'SIZE_SMALL')
      assert.deepEqual(calls[0].params.getAll('with'), xunlei ? ['hdr10', 'subtitle_files', 'task', 'public_share_tag'] : [])
      const headers = drive.downloadHeaders(url)
      assert.deepEqual(Object.keys(headers), ['User-Agent'])
      assert.match(headers['User-Agent'], xunlei ? /^ANDROID-com\.xunlei\.downloadprovider\// : /^ANDROID-com\.pikcloud\.pikpak\//)
    }
    for (const patch of [{ allow_download: false }, { kind: 'drive#folder' }, { id: 'other' }, { size: 991 },
      { links: { 'application/octet-stream': { url, can_download: false } } }]) {
      await assert.rejects(fixture({ ...link, ...patch }).drive.direct(item))
    }
    const blocked = fixture(link)
    await assert.rejects(blocked.drive.direct({ ...item, downloadBlocked: true }))
    assert.equal(blocked.calls.length, 0)
  })
}

test('Guangya accepts all six original URL aliases, but no expired or mismatched file', async () => {
  const fixture = (data, outer = {}) => driveFixture(Guangya, 'guangya', [{ code: 0, data, ...outer }])
  for (const key of ['signedURL', 'signedUrl', 'downloadUrl', 'download_url', 'url', 'cdnUrl']) {
    const { drive, calls } = fixture({ fileId: 'doc1', size: 987, [key]: url })
    assert.equal(await drive.direct(item), url)
    assert.equal(calls[0].path, '/userres/v1/get_res_download_url')
    const headers = drive.downloadHeaders(url)
    assert.deepEqual(Object.keys(headers).sort(), ['Referer', 'User-Agent'])
    assert.equal(headers.Referer, 'https://www.guangyapan.com/')
    assert.match(headers['User-Agent'], /Chrome\/131\./)
  }
  await assert.rejects(fixture({ url }, { allowDownload: false }).drive.direct(item))
  for (const patch of [{ fileId: 'other' }, { fileSize: 988 }, { canDownload: false }, { success: false }]) {
    await assert.rejects(fixture({ url, ...patch }).drive.direct(item))
  }
})

test('Mobile keeps account headers on the API only and checks personal file identity on download', async () => {
  const fixture = (data, outer = {}) => driveFixture(Mobile, 'c139', [{ code: 0, data, ...outer }],
    { cookie: true, access: 'authorization=test' })
  for (const body of [{ fileId: item.id, size: 987, downloadUrl: url }, { url }]) {
    const { drive, calls } = fixture(body)
    assert.equal(await drive.direct(item), url)
    assert.equal(calls[0].path, '/hcy/file/getDownloadUrl')
    assert.deepEqual(calls[0].payload, { fileId: item.id })
    const headers = drive.downloadHeaders(url)
    assert.deepEqual(Object.keys(headers).sort(), ['Referer', 'User-Agent'])
    assert.equal(headers.Referer, 'https://yun.139.com/')
    assert.match(headers['User-Agent'], /Chrome\/120\./)
  }
  await assert.rejects(fixture({ url }, { allowDownload: false }).drive.direct(item))
  for (const patch of [{ fileId: 'other' }, { size: 988 }, { disableDownload: true }, { success: false }]) {
    await assert.rejects(fixture({ url, ...patch }).drive.direct(item))
  }
})
