// Exercise selection, fresh listing, ShareDownload, the relay, tree and
// upload queue together. Storage, HTTP and cloud accounts stay in memory.
import { emptyCopyRecovery } from './support/drive.mjs'
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = name => readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const modules = ['core/Providers.ts','core/Links.ts','transfers/TransferModel.ts','cloud/Files.ts',
  'cloud/ContentLinks.ts','cloud/Capabilities.ts','cloud/ShareDownload.ets','transfers/DownloadSource.ets','transfers/RangePool.ets','transfers/DriveLength.ets',
  'cloud/uploads/UploadFile.ets','cloud/uploads/UploadTask.ets','cloud/uploads/UploadQueue.ets',
  ...['CopySource','CopyPolicy','DriveCopy','CopyTree','ShareOrigin','ShareCopy'].map(name => 'cloud/copy/' + name + '.ets')]
const code = modules.map(read).join('\n') + '\n' +
  read('cloud/uploads/PersonalUpload.ets').match(/function uploadError[\s\S]*?\n}/)[0]
const script = stripTypeScriptTypes(code, {mode:'transform'}) +
  '\nreturn {createShareCopy,shareCopySelection,Options,UploadQueue,ShareDownload,ShareOrigin}'
const tick = () => new Promise(resolve => setImmediate(resolve))
const folder = (id, name = id) => ({name, id, bytes:0, folder:true, download:''})
const sourceFile = () => ({name:'original.bin', id:'file', bytes:6, folder:false, modified:1200,
  grant:'old-grant', thumbnail:'https://expired.example/thumbnail', download:'https://expired.example/token'})

function setup(platform = 'quark', owner = 'source-user', serialize = false) {
  const s = {owner, current:true, bound:true, legacy:false, events:[], copies:[], releases:0, leases:0,
    active:0, writes:[], dirs:[], pins:0, cache:0, content:Buffer.from('abcdef'), row:sourceFile(),
    root:folder('folder'), nested:folder('nested'), path:[], url:'https://cdn.' + platform + '.cn/original'}
  s.entries = new Map([['', [s.row]]])
  const host = {uc:'drive.uc.cn', quark:'pan.quark.cn', pan115:'115cdn.com', pan123:'www.123pan.com', tianyi:'cloud.189.cn',
    wopan:'panservice.mail.wo.cn', baidu:'pan.baidu.com', pikpak:'mypikpak.com', guangya:'www.guangyapan.com'}[platform] ?? 'www.'+platform+'.com'
  s.link = {platform, url:'https://'+host+'/s/sample',
    code:'private-code', name:'private-title', label:'private-label'}
  const binding = {platform:platform === 'pan123' ? 'quark' : 'pan123', ownerId:'destination-user', valid:() => s.bound}
  const account = {
    ownerId: id => id === platform ? s.owner : binding.ownerId, knownWeb: () => s.legacy, watching: () => () => s.current,
    downloadId: () => s.owner, downloadOwner: async () => s.owner, watchCopy: target => target.valid
  }
  const drive = {
    async download(file, fast, valid) {
      s.fast = fast
      assert.ok(valid())
      assert.equal(file.id, 'private-copy')
      return {url:s.url, headers:{}, bytes:s.row.bytes}
    },
    async direct() {return {url:s.url, headers:{}, bytes:s.row.bytes}},
    close() {s.events.push('drive-close')}
  }
  class ShareSession {
    constructor(link) {this.link = link}
    usesAccount() {return !!this.signed}
    async listAfterLogin(...args) {this.signed = true; return this.list(...args)}
    async list(id, path) {
      if (s.problem) throw new Error(s.problem)
      s.events.push('list:' + id)
      assert.equal(this.link.code, 'private-code')
      assert.equal(path.at(-1)?.id ?? '', id)
      return s.entries.get(id).map(row => ({...row, grant:platform==='baidu' && row.folder ? row.grant : 'fresh-grant', download:s.missing ? '' : s.url}))
    }
    async prepareDownload(_id, items) {return items}
    async prepareRestore(items, path) {
      assert.equal(items[0].grant, 'fresh-grant')
      s.copies.push(path.map(row => row.id))
      return {platform, items, path}
    }
    cancel() {this.stopped = true}
  }
  class CopyCache {
    async create(size) {assert.equal(size, s.content.length); s.cache++; this.created = true; return {fd:1}}
    consumed(size) {assert.equal(size, s.content.length)}
    release() {}
    async readOnly() {return {fd:2, name:'private-cache'}}
    async dispose() {if (this.created) s.cache--}
  }
  class OnlineReader {
    constructor(url) {assert.equal(url, s.url)}
    async read(size, total, offset) {
      s.events.push('read')
      await s.onRead?.()
      return {data:Uint8Array.from(s.content).buffer, total:s.changedTotal ?? total, type:'application/octet-stream', version:'"v1"'}
    }
    close() {s.events.push('reader-close')}
  }
  class UploadSession {
    constructor(platform, parent, _cookie, valid) {Object.assign(this, {platform, parent, valid})}
    check() {if (!this.valid() || this.closed) throw new Error('account')}
    async checkAccount() {this.check()}
    async copyVacancy(name) {s.events.push('vacant:' + name); return true}
    async directory(name) {s.dirs.push(name); return {id:'target-' + name}}
    close() {this.closed = true}
  }
  const env = {
    CopyRecovery:emptyCopyRecovery, AccountStore:account, DriveLogin:{open:async () => drive, expired:err => /登录已过期/.test(err.message)},
    Queue:{options:()=>({limit:0,retryLimit:s.retryLimit??2}),configuredLanes:()=>0},
    deviceInfo:{sdkApiVersion:26},
    ShareSession, CopyCache, OnlineReader, UploadSession, UploadRow:null, UploadSelection:class {},
    temporarySubject:async () => 'subject', TemporaryCopies:{async create() {
      s.leases++
      s.events.push('lease')
      await s.onLease?.()
      return {confirmed:!s.unverified,item:{file:{...s.row, id:'private-copy', ...s.privateRow}, path:[]}, release() {s.releases++; s.events.push('release')}}
    }},
    originalFile:async (_platform, item) => {
      s.events.push('direct')
      assert.equal(item.grant,'fresh-grant')
      if (s.needRestore) throw new Error('光鸭要求先转存，此文件无法直接下载')
      if (item.exactBytes === false || !item.bytes) {
        if (platform === 'ctfile') item.bytes = s.ctSize ?? s.content.length
        return {url:item.download, headers:s.headers ?? {}}
      }
      return {url:item.download, headers:{}, bytes:item.bytes}
    },
    rcp:{Request:class {
      constructor(url, method, headers) {
        assert.equal(url, s.url)
        assert.equal(method,'GET')
        assert.equal(headers.Range,'bytes=0-0')
      }
    },createSession() {
      return {async fetch(req) {
        assert.ok(s.pins >= 1)
        s.events.push('probe')
        await s.onProbe?.()
        if (s.interrupt) {
          const events=req.configuration.tracing.httpEventsHandler
          events.onHeaderReceive({'Retry-After':'30'})
          events.onStatusCodeReceive(s.status)
          req.destination(s.content.buffer)
          throw new Error('response body exceeds one byte')
        }
        req.destination(Uint8Array.of(97).buffer)
        return {statusCode:s.status ?? 206, headers:{'Content-Range':'bytes 0-0/'+(s.measured ?? s.content.length)}}
      }, cancel() {}, close() {}}
    }},
    downloadRefresh:() => s.refresh, supportsRapid:() => true,
    async reuseOriginal() {s.reused = true; throw new Error('unexpected write from public metadata')},
    uploadAccess:async () => 'destination-token', uploadParent:async (_, parent) => parent,
    async sendFile(session, file) {
      session.check()
      assert.equal(s.leases, s.releases)
      s.events.push('upload')
      s.writes.push([session.platform, session.parent, file.name, s.payload.toString()])
      return 'confirmed'
    },
    WifiAccess:{async acquire() {s.pins++; return true}, valid:() => s.wifi !== false, async release() {s.pins--}},
    hash:{createHash(kind) {
      const instance = createHash(kind)
      return {update:block=>instance.update(Buffer.from(block)), digest:()=>instance.digest('hex')}
    }},
    fs:{async write(_fd, data) {s.payload = Buffer.from(data); return data.byteLength},
      async fsync() {}, async close() {}, async stat() {return {size:6,location:1,isFile:() => true,isSymbolicLink:() => false}}},
    util:{TextEncoder:class {encodeInto(t) {return new TextEncoder().encode(t)}}}, extension:() => 'bin', mimeOf:() => '',
    deviceInfo:{sdkApiVersion:26}, setInterval:() => ++s.active, clearInterval:() => {s.active--}
  }
  if (serialize) {
    const gate = stripTypeScriptTypes(read('cloud/TemporaryCopies.ets'),{mode:'transform'})+'\nreturn TemporaryCopies'
    s.inPrepare=0
    s.prepared=[]
    s.held=new Set()
    const mocks={
      hash:env.hash, util:{...env.util,generateRandomUUID:()=>randomUUID()},
      AccountStore:{...account,expired:()=>false},
      TemporaryDirectory:class {
        constructor(record){this.record=record}
        async create(request){
          this.record.copy='confirmed'
          assert.equal(++s.inPrepare,1)
          s.prepared.push(request.items[0].id)
          try {
            await tick()
            await s.inPreparation?.(request)
            return {path:[],file:{...request.items[0],id:'private-copy'}}
          } finally { s.inPrepare-- }
        }
      }
    }
    const jobs=new Function(...Object.keys(mocks),gate)(...Object.values(mocks))
    jobs.ledger={hold:id=>s.held.add(id),stage(){},release:id=>s.held.delete(id),pending:()=>[]}
    env.TemporaryCopies=jobs
  }
  const app = new Function(...Object.keys(env), script)(...Object.values(env))
  const context = {cacheDir:'/cache',getApplicationContext:() => ({on() {},off() {}})}
  s.options = Object.assign(new app.Options(), {wifi:true})
  s.local = () => new app.ShareDownload(s.link,s.options,new ShareSession(s.link),()=>s.current)
  s.reader = () => new app.ShareOrigin(s.link,s.path,s.row,s.options,()=>s.current,binding).open(()=>{})
  s.selected = app.shareCopySelection
  s.source = (file = s.row) => app.createShareCopy(context,s.link,s.path,file,s.options,() => s.current,binding)
  s.run = source => app.UploadQueue.copy(context, binding.platform, '0', Array.isArray(source) ? source : [source], '', binding)
  s.queue = app.UploadQueue
  s.check = () => {
    assert.equal(s.releases, s.leases)
    assert.equal(s.active, 0)
    assert.equal(s.cache, 0)
    assert.equal(s.pins, 0)
    assert.doesNotMatch(JSON.stringify(s.queue.rows()), /private-code|destination-token|fresh-grant|https:/)
  }
  return s
}

test('only authorized rounded listings use a one-byte probe on their original ticket', async () => {
  for (const platform of ['lanzou', 'ilanzou', 'feijipan', 'ctfile']) {
    const s = setup(platform, '')
    if (platform === 'ctfile') s.row.bytes = 0
    else Object.assign(s.row, {bytes:1024, exactBytes:false})
    assert.ok(s.selected(s.row, platform))
    assert.ok(!s.selected(s.row, 'quark'))
    assert.ok(!s.selected({...s.row, bytes:0, exactBytes:true}, platform))
    assert.ok(!s.selected({...s.row, restoreBlocked:true}, platform))
    const source = s.source()
    assert.ok(source.pendingLength)
    assert.equal(source.bytes, 0)
    assert.equal(s.events.length, 0)
    await s.run(source)
    await tick()
    assert.deepEqual(s.writes, [['pan123', '0', 'original.bin', 'abcdef']], platform)
    assert.deepEqual(s.events.filter(x=>['direct','probe','read'].includes(x)), ['direct','probe','read'])
    assert.equal(s.queue.rows()[0].total, 6)
    assert.equal(source.bytes, 6)
    assert.equal(s.leases, 0)
    s.check()
  }
})

test('only explicit rate limits during a one-byte probe reach the copy queue as throttling',async()=>{
  for(const [status,interrupt] of [[401],[403],[429],[503],[429,true],[503,true]]) {
    const s=setup('feijipan','')
    s.interrupt=interrupt
    Object.assign(s.row,{bytes:1024,exactBytes:false})
    s.status=status
    await s.run(s.source())
    await tick()
    const row=s.queue.rows()[0]
    assert.equal(row.error.includes('频繁'),status===429||!!interrupt,String(status))
    assert.ok(!s.events.includes('read'))
    assert.equal(s.writes.length,0)
    if(row.retryable)s.queue.remove(row.id)
    s.check()
  }
})

test('rounded sizes fail closed on missing authorization, changed lengths or failed target limits', async () => {
  for (const mode of ['noRange','oversize','changed','ctfile','wifi','account','cookie','cancel']) {
    const s = setup(mode === 'ctfile' ? 'ctfile' : 'feijipan', '')
    Object.assign(s.row, {bytes:mode === 'ctfile' ? 0 : 1024, exactBytes:false})
    if (mode === 'noRange') s.status = 200
    if (mode === 'oversize') s.measured = Number.MAX_SAFE_INTEGER
    if (mode === 'changed') s.changedTotal = 7
    if (mode === 'ctfile') s.ctSize = 7
    if (mode === 'cookie') s.headers = {Cookie:'private-code'}
    let finish
    s.onProbe = () => {
      if (mode === 'wifi') s.wifi = false
      if (mode === 'account') s.bound = false
      if (mode === 'cancel') return new Promise(resolve => {finish = resolve})
    }
    await s.run(s.source())
    await tick()
    if (mode === 'cancel') {
      s.queue.pause(s.queue.rows()[0].id)
      await tick()
      assert.equal(s.pins, 1) // Only the outstanding RCP request still owns a Wi-Fi reference.
      finish()
      await tick()
    }
    assert.equal(s.events.includes('read'), mode === 'changed', mode)
    assert.equal(s.writes.length, 0)
    const row = s.queue.rows()[0]
    assert.ok(!row.finished)
    if (row.retryable) {
      assert.ok(['cancel','wifi'].includes(mode), mode)
      assert.equal(s.active, 1)
      s.queue.remove(row.id)
    }
    s.check()
  }
})

test('a shared tree checks permissions and lengths before creating even the first directory', async () => {
  for (const mode of ['ready','noRange','missing','denied','login']) {
    const s = setup(mode === 'login' ? 'quark' : 'ilanzou', '')
    if (mode !== 'login') Object.assign(s.row, {bytes:1024, exactBytes:false})
    if (mode === 'noRange') s.status = 200
    if (mode === 'missing') s.missing = true
    s.entries.set('', [s.root])
    s.entries.set(s.root.id, mode === 'denied' ?
      [s.row, {...s.row, id:'other', name:'skipped.bin', downloadBlocked:true}] : [s.row])
    s.onProbe = () => assert.deepEqual(s.dirs, [])
    await s.run(s.source(s.root))
    await tick()
    assert.equal(s.events.includes('probe'), mode === 'ready' || mode === 'noRange', mode)
    assert.equal(s.dirs.length, mode === 'ready' ? 1 : 0, mode)
    assert.equal(s.writes.length, mode === 'ready' ? 1 : 0, mode)
    if (mode === 'ready') assert.equal(s.queue.rows()[0].total, 6)
    s.check()
  }
})

test('explicitly queued share copies use a fresh original and release temporary objects before upload', async () => {
  const s = setup()
  s.row.md5 = createHash('md5').update(s.content).digest('hex')
  const selected = s.source()
  s.link.code = 'mutated'
  s.options.quarkFast = true
  assert.equal(s.events.length, 0)
  await s.run(selected)
  await tick()
  assert.deepEqual(s.writes, [['pan123', '0', 'original.bin', 'abcdef']])
  assert.equal(s.fast, false)
  assert.ok(!s.reused)
  assert.equal(s.leases, 1)
  assert.ok(s.events.indexOf('reader-close') < s.events.indexOf('release'))
  assert.ok(s.events.indexOf('release') < s.events.indexOf('upload'))
  assert.equal(s.events.filter(v => v === 'list:').length, 2)
  s.check()
})

test('public shares can copy without an owner only through the permitted guest route', async () => {
  const s = setup('quark', '')
  s.options.quarkGuest = true
  s.entries.set('', [s.root])
  s.entries.set(s.root.id, [s.row])
  s.path = [s.root]
  await s.run(s.source())
  await tick()
  assert.equal(s.writes.length, 1)
  assert.ok(s.events.includes('direct'))
  assert.equal(s.leases, 0)
  s.check()
  for (const mode of ['login', 'legacy', 'expired']) {
    const f = setup('quark', '')
    if (mode === 'legacy') f.legacy = true
    if (mode === 'expired') f.problem = '登录已过期 https://private.example/'
    await f.run(f.source())
    await tick()
    assert.equal(f.writes.length, 0)
    assert.match(f.queue.rows()[0].error, /登录来源网盘/)
    f.check()
  }
})

test('a whole shared folder is checked before creation and child grants retain the exact ancestors', async () => {
  const s = setup()
  s.entries.set('', [s.root])
  s.entries.set(s.root.id, [s.nested])
  s.entries.set(s.nested.id, [s.row])
  await s.run(s.source(s.root))
  await tick()
  assert.deepEqual(s.dirs, ['folder', 'nested'])
  assert.deepEqual(s.copies, [['folder', 'nested']])
  assert.deepEqual(s.writes, [['pan123', 'target-nested', 'original.bin', 'abcdef']])
  s.check()
  for (const bad of [{downloadBlocked:true}, {restoreBlocked:true}, {exactBytes:false}, {name:'../bad'}]) {
    const f = setup()
    f.entries.set('', [f.root])
    f.entries.set(f.root.id, [f.row, {...f.row, id:'denied', name:'denied.bin', ...bad}])
    await f.run(f.source(f.root))
    await tick()
    assert.equal(f.dirs.length + f.copies.length + f.writes.length, 0)
    assert.ok(!f.queue.rows()[0].finished)
    f.check()
  }
})

test('123 share copies distinguish files from folders that use the same numeric ID', async () => {
  for (const mode of ['file', 'tree', 'parent', 'duplicate', 'other-provider']) {
    const s = setup(mode === 'other-provider' ? 'quark' : 'pan123')
    s.root.id = mode === 'parent' ? '7' : '1'
    s.nested.id = s.row.id = '7'
    const rows = [s.nested, s.row]
    if (mode === 'duplicate') rows.push({...s.row, name:'second.bin'})
    if (mode === 'tree' || mode === 'parent') {
      s.entries.set('', [s.root])
      s.entries.set(s.root.id, mode === 'parent' ? [s.row] : rows)
      if (mode === 'tree') s.entries.set(s.nested.id, [])
      await s.run(s.source(s.root))
    } else {
      s.entries.set('',rows)
      await s.run(s.source())
    }
    await tick()
    if (mode === 'duplicate' || mode === 'other-provider') {
      assert.equal(s.writes.length + s.leases, 0, mode)
      assert.match(s.queue.rows()[0].error, /来源文件已变化/, mode)
    } else {
      assert.deepEqual(s.writes, [['quark', mode === 'file' ? '0' : 'target-folder', 'original.bin', 'abcdef']], mode)
      assert.deepEqual(s.copies, [mode === 'file' ? [] : [s.root.id]], mode)
      if (mode === 'tree') assert.deepEqual(s.dirs, ['folder','nested'])
    }
    s.check()
  }
})

test('denials, source or destination replacement, changed bytes and late leases never reach the target', async () => {
  for (const mode of ['denied', 'owner', 'binding', 'changed', 'digest', 'wifi', 'late']) {
    const s = setup(mode === 'digest' ? 'uc' : 'quark')
    if (mode === 'digest') s.options.ucGuest = false // Verify the temporary copy's digest.
    if (mode === 'digest') s.row.contentRevision = '0'.repeat(32)
    s.onRead = () => {
      if (mode === 'denied') s.row.downloadBlocked = true
      if (mode === 'owner') s.owner = 'replacement'
      if (mode === 'binding') s.bound = false
      if (mode === 'changed') s.row.modified++
      if (mode === 'wifi') s.wifi = false
    }
    let release
    if (mode === 'late') s.onLease = () => new Promise(resolve => {release = resolve})
    await s.run(s.source())
    await tick()
    if (mode === 'late') {
      s.queue.pause(s.queue.rows()[0].id)
      await tick()
      release()
      await tick()
    }
    assert.equal(s.writes.length, 0, mode)
    assert.equal(s.leases, 1, mode)
    const row = s.queue.rows()[0]
    if (mode === 'denied') assert.match(row.error, /不允许复制/)
    if (row.retryable) {
      assert.ok(['wifi', 'late'].includes(mode), mode)
      assert.equal(s.active, 1) // One account watcher until the paused row is removed.
      s.queue.remove(row.id)
    }
    s.check()
  }
})

test('simultaneous share copies serialize the signed restore step without blocking unrelated uploads', async()=>{
  for (const failure of [false,true]) {
    const s=setup('quark','source-user',true)
    const files=[s.row,{...s.row,id:'two',name:'second.bin'},{...s.row,id:'three',name:'third.bin'}]
    s.entries.set('',files)
    if (failure) s.inPreparation=req=>{if(req.items[0].id==='two')throw new Error('拒绝转存')}
    assert.equal(await s.run(files.map(file=>s.source(file))),3)
    for (let i=0;i<20 && (s.prepared.length<3 || s.held.size || s.active);i++) await tick()
    await tick()
    assert.deepEqual(s.prepared,['file','two','three'])
    assert.deepEqual(s.writes.map(write=>write[2]).sort(), failure ? ['original.bin','third.bin'] :
      ['original.bin','second.bin','third.bin'])
    assert.equal(s.inPrepare,0)
    assert.equal(s.held.size,0)
    s.check()
  }
})

test('public listings that need an account for the actual file cannot leave empty destination folders',async()=>{
  for(const platform of ['pan115','tianyi','wopan','baidu','baidu-public']){
    const s=setup(platform.split('-')[0],'')
    if(platform.startsWith('baidu')) {
      Object.assign(s.root,{id:'folder',grant:'789'})
      s.row.id='123'
      if(platform==='baidu-public')s.url='https://d.pcs.baidu.com/file'
    }
    s.missing=platform!=='baidu-public'
    s.entries.set('',[s.root])
    s.entries.set(s.root.id,[s.row])
    await s.run(s.source(s.root))
    await tick()
    if(platform==='baidu-public'){
      assert.equal(s.dirs.length,1)
      assert.equal(s.writes.length,1)
    } else {
      assert.equal(s.dirs.length,0,platform)
      assert.equal(s.writes.length,0,platform)
      assert.match(s.queue.rows()[0].error,/登录/,platform)
    }
    s.check()
  }
})

test('a missing source digest still allows the original temporary local download',async()=>{
  for(const platform of ['pikpak','guangya']){
    const s=setup(platform)
    s.unverified=true
    s.needRestore=platform==='guangya'
    const local=s.local()
    const [selected]=await local.select([{...s.row,grant:'fresh-grant',download:''}],[],false)
    const ticket=await local.ticket(selected,[])
    assert.equal(ticket.source.url,s.url)
    assert.equal(s.leases,1)
    ticket.lease.release()
    local.close()
    s.check()
  }
})

test('an unconfirmed private file can leave the account only after checking the source digest and actual bytes',async()=>{
  const gcid = 'gcid:' + createHash('sha1').update(createHash('sha1').update('abcdef').digest()).digest('hex')
  for (const platform of ['pikpak','guangya']) {
    for (const mode of ['no-proof','wrong-content','verified-content','direct','missing-private','wrong-private']) {
      if (platform !== 'pikpak' && mode.endsWith('-private')) continue
      const s=setup(platform)
      s.unverified=true
      s.missing=mode!=='direct'
      s.needRestore=platform==='guangya' && mode!=='direct'
      if (mode!=='no-proof' && mode!=='direct') {
        if (platform==='pikpak') s.row.contentRevision = gcid
        else s.row.md5=createHash('md5').update('abcdef').digest('hex')
      }
      if (mode==='wrong-content') s.content=Buffer.from('secret')
      if (mode==='missing-private') s.privateRow={contentRevision:undefined}
      if (mode==='wrong-private') s.privateRow={contentRevision:'gcid:'+'a'.repeat(40)}
      await s.run(s.source())
      await tick()
      const msg=platform+' '+mode
      const succeeds = mode==='verified-content'||mode==='direct'
      assert.equal(s.writes.length,succeeds?1:0,msg)
      assert.equal(s.leases,mode==='no-proof'||mode==='direct'?0:1,msg)
      if (mode==='no-proof' || mode.endsWith('-private')) assert.ok(!s.events.includes('read'),msg)
      if (mode==='no-proof') assert.match(s.queue.rows()[0].error,/请先转存到个人网盘再复制/,msg)
      assert.ok(!s.reused,msg)
      s.check()
    }
  }
})

test('a PikPak folder lacking an original link and a GCID fails before creating any destination directory',async()=>{
  const s=setup('pikpak')
  s.missing=true
  s.row.md5=createHash('md5').update(s.content).digest('hex')
  s.entries.set('',[s.root])
  s.entries.set(s.root.id,[s.row])
  await s.run(s.source(s.root))
  await tick()
  assert.match(s.queue.rows()[0].error,/请先转存到个人网盘再复制/)
  assert.equal(s.dirs.length+s.writes.length+s.leases,0)
  s.check()
})

test('share renewal rechecks the whole path, retains the same lease and never requests a fast transfer',async()=>{
  for (const [platform,owner] of [['quark','source-user'],['uc','source-user'],['quark','']]) {
    const s=setup(platform,owner)
    Object.assign(s.options,{quarkGuest:!owner,ucGuest:false,quarkFast:true})
    s.entries.set('',[s.root])
    s.entries.set(s.root.id,[s.nested])
    s.entries.set(s.nested.id,[s.row])
    s.path=[s.root,s.nested]
    const reader=s.reader()
    let refreshed=0
    s.refresh=async(current,register,allowFast)=>{
      assert.equal(allowFast,false)
      assert.ok(current())
      assert.equal(s.releases,0)
      refreshed++
      return {url:s.url+'?new='+refreshed,headers:{Accept:'*/*'},bytes:s.content.length}
    }
    const first=await reader.ticket()
    s.refresh=()=>{throw new Error('different resolver')}
    for (let i=1;i<=2;i++) {
      const next=await reader.renew(s.content.length)
      assert.deepEqual(next,{url:s.url+'?new='+i,headers:{Accept:'*/*'},bytes:6})
    }
    assert.equal(first.url,s.url)
    assert.equal(refreshed,2)
    assert.deepEqual(s.events.filter(v=>v.startsWith('list:')),Array(3).fill(['list:','list:folder','list:nested']).flat())
    assert.equal(s.leases,owner?1:0)
    assert.equal(s.copies.length,s.leases)
    assert.equal(s.releases,0)
    reader.close()
    reader.close()
    s.check()
  }
})

test('share renewal refuses missing authority, changed identity, denial, replacement owners and unrelated tickets',async()=>{
  for(const [mode,reason] of [['none','copy-denied'],['expected','copy-changed'],['folder','copy-changed'],
    ['blocked','copy-denied'],['size','copy-changed'],['fast','copy-reply'],['owner','account'],
    ['target','account'],['limit','rate-limit'],['sidecar','copy-reply']]){
    const s=setup()
    s.entries.set('',[s.root])
    s.entries.set(s.root.id,[s.row])
    s.path=[s.root]
    const reader=s.reader()
    let refreshed=0, released=0
    if(mode!=='none')s.refresh=async()=>{
      refreshed++
      if(mode==='owner')s.owner='another'
      if(mode==='target')s.bound=false
      if(mode==='limit')throw new Error('HTTP 429')
      return {url:s.url,headers:{},bytes:mode==='size'?7:6,fast:mode==='fast',
        release:mode==='sidecar'?()=>released++:undefined}
    }
    await reader.ticket()
    if(mode==='folder')s.root.name='changed'
    if(mode==='blocked')s.row.restoreBlocked=true
    await assert.rejects(reader.renew(mode==='expected'?7:6),{message:reason},mode)
    assert.equal(refreshed,['none','expected','folder','blocked'].includes(mode)?0:1,mode)
    assert.equal(released,mode==='sidecar'?1:0)
    assert.equal(s.leases,1)
    assert.equal(s.releases,0)
    reader.close()
    s.check()
  }
})

test('share renewal cancels an in-flight resolver and rejects late tickets without releasing the lease twice',async()=>{
  const s=setup()
  const reader=s.reader()
  let finish, cancelled=0, disposed=0
  s.refresh=(current,register)=>new Promise(resolve=>{
    register(()=>cancelled++)
    finish=()=>{
      assert.equal(current(),false)
      resolve({url:s.url,bytes:6,headers:{},release:()=>disposed++})
    }
  })
  await reader.ticket()
  const request=reader.renew(6)
  await tick()
  await assert.rejects(reader.renew(6),/copy-reply/)
  reader.close()
  assert.equal(cancelled,1)
  assert.equal(s.releases,1)
  finish()
  await assert.rejects(request,/stopped/)
  assert.equal(disposed,1)
  assert.equal(s.leases,1)
  await assert.rejects(reader.renew(6),/stopped/)
  s.check()
})

test('a refused share CDN URL can refresh without a second restore, self transfer or upload',async()=>{
  for(const mode of ['fresh','disabled','same','budget','changed','stopped','limited']){
    const s=setup()
    if(mode==='disabled')s.retryLimit=0
    let renewals=0,reads=0
    s.onRead=()=>{
      reads++
      if(mode==='limited')throw Error('rate-limit')
      if(mode!=='fresh'||reads===1)throw Error('denied')
    }
    s.refresh=async(current,register,allowFast)=>{
      assert.ok(current())
      assert.equal(allowFast,false)
      assert.equal(s.releases,0)
      renewals++
      if(mode==='stopped')s.current=false
      if(mode!=='same')s.url+='?renewed='+renewals
      return {url:s.url,headers:{},bytes:mode==='changed'?7:s.content.length}
    }
    await s.run(s.source())
    await tick()
    assert.equal(renewals,mode==='disabled'||mode==='limited'?0:mode==='budget'?2:1,mode)
    assert.equal(reads,mode==='fresh'?2:mode==='budget'?3:1,mode)
    assert.equal(s.leases,1,mode)
    assert.equal(s.copies.length,1,mode)
    assert.equal(s.fast,false,mode)
    assert.equal(s.writes.length,mode==='fresh'?1:0,mode)
    assert.ok(!s.reused)
    if(mode==='limited'){
      const row=s.queue.rows()[0]
      assert.ok(row.retryable)
      assert.equal(s.active,1)
      s.queue.remove(row.id)
      await tick()
    }
    s.check()
  }
})
