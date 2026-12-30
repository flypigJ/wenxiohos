// Mirrors the page-level cases in a2d9f03/test/pan123_session_test.dart.
// Both kinds of directory use one simulated clock and an in-memory transport.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { loadDrive } from './support/drive.mjs'

const source = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/ContentLinks.ts',
  'cloud/ExtraShares.ets'].map(name => readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const build = new Function('Pan123Listing', 'panFileMatches', 'rcp', 'util', 'setTimeout',
  stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn { ExtraShares, parseLinks }')
const row = id => ({ FileId:id, FileName:'item'+id, Type:0, Size:1 })
const page = (id, Next = '-1') => ({code:0,data:{InfoList:[row(id)],Next}})
const flush = () => new Promise(resolve => setImmediate(resolve))
const throttle = {code:100011}

function fixture(replies) {
  const s = { now: Date.UTC(2025, 0, 1), calls: [], waits: [], timers: new Map(), hold: false, busy: 0, peak: 0 }
  class Clock extends Date { static now() { return s.now } }
  const delay = (fn, ms) => {
    s.waits.push(ms)
    const id = s.waits.length
    if (s.hold) s.timers.set(id, fn)
    else { s.now += ms; queueMicrotask(fn) }
    return id
  }
  const rcp = {
    Request:class { constructor(address,method,headers) { Object.assign(this,{url:new URL(address),method,headers}) } },
    createSession:config => ({close(){},cancel(){},async fetch(request) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect, false)
      s.calls.push({...request, at:s.now})
      s.peak = Math.max(s.peak, ++s.busy)
      const response = replies.shift()
      assert.ok(response, 'unexpected request')
      const result = await response
      const data = JSON.stringify(result)
      request.destination?.(new TextEncoder().encode(data).buffer)
      s.busy--
      return {statusCode:result.http ?? 200, headers:result.headers ?? {}, toString:()=>data}
    }})
  }
  const api = loadDrive(['drives/Transport.ets','drives/Pan123.ets'],['Pan123','DriveTransport','Pan123Listing','panFileMatches','util'], {
    rcp, Date:Clock, setTimeout:delay, clearTimeout:id=>s.timers.delete(id),
    AccountStore:{confirm:async()=>{await s.confirm?.();return true},valid:()=>true}
  })
  const { ExtraShares, parseLinks } = build(api.Pan123Listing, api.panFileMatches, rcp, api.util, delay)
  const login = {platform:'pan123',access:'fixture',cookie:false}
  s.personal = () => new api.Pan123(login,new api.DriveTransport(login))
  s.share = () => new ExtraShares(parseLinks('https://www.123pan.com/s/fixture?pwd=Ab12')[0])
  return s
}

test('123 retries a throttled second page with the exact same cursor and no repeated items', async () => {
  const s = fixture([page(1,'cursor+a'), throttle, page(2)])
  assert.deepEqual((await s.personal().list('8')).map(item=>item.id),['1','2'])
  assert.deepEqual(s.calls.map(r=>r.url.searchParams.get('next')),['0','cursor+a','cursor+a'])
  assert.deepEqual(s.waits,[600,2000])
})

test('123 repeated throttling stops after two retries and shares the remaining cooldown with guest listings', async () => {
  const s = fixture([throttle,{code:'429'},throttle,page(1)])
  await assert.rejects(s.personal().list('0'),/频繁|限流/)
  assert.equal(s.calls.length,3)
  await s.share().list('')
  assert.deepEqual(s.waits,[2000,5000,10000])
  assert.equal(s.calls.length,4)
})

test('123 honors numeric and HTTP-date Retry-After for both endpoints, keeping guest credentials separate', async () => {
  for (const guest of [true,false]) {
    for (const asDate of [true,false]) {
      const headers = {}
      const s = fixture([{http:429,headers}, page(8)])
      headers['Retry-After'] = asDate ? [new Date(s.now+7000).toUTCString()] : '7'
      const [file] = await (guest ? s.share() : s.personal()).list('4')
      assert.equal(file.id,'8')
      assert.deepEqual(s.waits,[7000])
      assert.equal(s.calls[0].url.href,s.calls[1].url.href)
      for (const req of s.calls) {
        assert.equal(req.method,'GET')
        assert.equal(req.headers['authorization'],guest ? undefined : 'Bearer fixture')
        assert.equal(req.url.searchParams.get('SharePwd'),guest ? 'Ab12' : null)
      }
    }
  }
})

test('123 serializes concurrent personal and share reads while preserving each parent and page', async () => {
  const s = fixture([page(1,'n'),page(2,'n'),page(3),page(4)])
  const [a,b] = await Promise.all([s.personal().list('10'),s.share().list('20')])
  assert.equal(s.peak,1)
  assert.deepEqual(a.map(r=>r.id),['1','3'])
  assert.deepEqual(b.map(r=>r.id),['2','4'])
  assert.deepEqual(s.calls.map(r=>r.url.searchParams.get('parentFileId') ?? r.url.searchParams.get('ParentFileId')),
    ['10','20','10','20'])
  assert.deepEqual(s.calls.map(r=>r.url.searchParams.get('Page')),['1','1','1','2'])
  assert.deepEqual(s.waits,[600,600,600])
})

test('123 close wakes a cooldown immediately, cancels queued pages and retains the cooldown for later work', async () => {
  for (const guest of [true,false]) {
    const s = fixture([throttle,page(1)])
    s.hold = true
    const first = guest ? s.share() : s.personal()
    const second = guest ? s.personal() : s.share()
    const a = assert.rejects(first.list('1'),/停止/)
    await flush()
    assert.equal(s.timers.size,1)
    const b = assert.rejects(second.list('2'),/停止/)
    second.cancel?.()
    second.close?.()
    await b
    first.cancel?.()
    first.close?.()
    await a
    assert.equal(s.timers.size,0)
    assert.equal(s.calls.length,1)
    s.hold = false
    await s.personal().list('3')
    assert.equal(s.calls.length,2)
    assert.deepEqual(s.waits,[2000,2000])
  }
})

test('123 never replays writes, profile calls, authorization errors or generic server failures', async () => {
  for (const response of [throttle, {http:429}]) {
    const s = fixture([page(1),response,response])
    const drive = s.personal()
    const [item] = await drive.list('0')
    await assert.rejects(drive.change([item],'4'))
    await assert.rejects(drive.identify())
    assert.equal(s.calls.length,3)
    assert.equal(s.calls[1].method,'POST')
    assert.deepEqual(s.waits,[])
  }
  for (const response of [{code:'20101'}, {http:403}, {http:503}, {code:9001}]) {
    const s = fixture([response])
    await assert.rejects(s.personal().list('0'))
    assert.equal(s.calls.length,1)
  }
})

test('123 rechecks listed versions after awaiting the account check, before sending a request',async()=>{
  for(const action of [
    (drive,item)=>drive.change([item]),
    (drive,item)=>drive.change([item],'3'),
    (drive,item)=>drive.writeName('0','new.txt',item),
    (drive,item)=>drive.share([item],'Ab12',7),
    (drive,item)=>drive.direct(item)
  ]) {
    const s = fixture([page(1),{code:0,data:{InfoList:[{...row(1),S3KeyFlag:'new'}]}}])
    const drive = s.personal()
    const [item] = await drive.list('0')
    s.confirm = async()=>{s.confirm=undefined; await drive.list('0')}
    await assert.rejects(action(drive,item),/刷新/)
    assert.deepEqual(s.calls.map(c=>c.method),['GET','GET'])
  }
})

test('123 guest rows and later-page denials also disable temporary downloads, retaining manual save permissions', async () => {
  for (const at of ['row','page','envelope']) {
    const denied = { CanDownload:false }
    const s = fixture([{ code:0,data:{InfoList:[{...row(1), ...(at === 'row' ? denied : {})}],Next:'next'} },
      { code:0,...(at === 'envelope' ? denied : {}),data:{ InfoList:[row(2)],Next:'-1',...(at === 'page' ? denied : {}) } }])
    const [one,two] = await s.share().list('')
    assert.equal(one.downloadBlocked, true)
    assert.equal(!!two.downloadBlocked, at !== 'row')
    assert.ok(!one.restoreBlocked && !two.restoreBlocked)
  }
})

test('123 guest metadata belongs to the exact kind when a folder and file use the same ID', async () => {
  const file = {...row(1), Etag:'file-etag', S3KeyFlag:'file-s3', StorageNode:'file-storage'}
  const folder = {...row(1), Type:1, FileName:'directory', S3KeyFlag:'dir-s3', Etag:'dir-etag', StorageNode:'dir-storage'}
  const s = fixture([{code:0,data:{InfoList:[file,folder],Next:'-1'}}])
  const share = s.share()
  const [item,directory] = await share.list('')
  const request = {platform:'pan123',items:[directory,item]}
  share.restore(request)
  assert.deepEqual(request.details,[
    {id:'1',folder:true,etag:folder.Etag,s3:folder.S3KeyFlag,storage:folder.StorageNode},
    {id:'1',folder:false,etag:file.Etag,s3:file.S3KeyFlag,storage:file.StorageNode}
  ])
  item.folder=true
  assert.throws(()=>share.restore({platform:'pan123',items:[item]}))
})

test('123 guest copy uses only a consistent, full original Etag from the selected directory', async () => {
  const hash = 'abcdef0123456789abcdef0123456789'
  const variants = [{}, {ParentFileId:'33'}, {Type:1}, {Size:0}, {md5:'1'.repeat(32)},
    {Etag:'',etag:hash}, {Etag:hash+'-2'}, {id:'88'}, {CanDownload:false}]
  const items = variants.map((patch,i)=>({...row(i+1), Etag:hash.toUpperCase(),ParentFileId:'7',...patch}))
  const s = fixture([{code:0,data:{InfoList:items,Next:'-1'}}])
  const files = await s.share().list('7')
  assert.equal(files[0].md5,hash)
  assert.equal(files[0].contentRevision,hash)
  for (const file of files.slice(1)) assert.equal(file.md5,undefined)
})
