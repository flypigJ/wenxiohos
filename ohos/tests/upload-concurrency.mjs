// The real selection, upload task and shared queue run against in-memory
// picker, file and provider boundaries. No remote grants or files are used.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { test } from 'node:test'
import { loadDrive } from './support/drive.mjs'

const tick = () => new Promise(resolve => setImmediate(resolve))

function setup() {
  const s = {started: [], completed: [], checks: [], running: new Map(), selected: [],
    open: new Set(), uncertain: new Set(), peak: 0, revoked: new Set(), verified: [], failures: new Map()}
  const stat = {size: 8, location: 1, mtime: 10, isFile:() => true, isDirectory:() => false,
    isSymbolicLink:() => false}
  const handle = name => {
    const file = {name, fd: Symbol(name)}
    s.open.add(file.fd)
    return file
  }
  const context = {getApplicationContext: () => ({on(_, callback) {s.lifecycle = callback}, off() {}})}
  const modules = ['UploadFile', 'UploadSelection', 'UploadTask', 'UploadQueue'].map(name => 'uploads/' + name + '.ets')
  modules.push('uploads/UploadLocation.ts')
  const {UploadQueue: q} = loadDrive(modules, ['UploadQueue'], {
    UploadRow: null, deviceInfo: {sdkApiVersion: 26}, setInterval(fn) {s.watch = fn; return 1}, clearInterval() {},
    hash: {createHash(kind) {
      const hash = createHash(kind)
      return {update(bytes) {hash.update(Buffer.from(bytes))}, digest: () => hash.digest('hex')}
    }},
    AccountStore: {watching: platform => () => !s.revoked.has(platform), ownerId: () => s.owner ?? 'account'},
    uploadError: reason => reason, uploadAccess: async () => 'binding', uploadParent: async (_, parent) => parent,
    extension: () => 'bin', mimeOf: () => 'application/octet-stream', supportsRapid: () => false,
    pickedUri: uri => uri.startsWith('file://docs/'), fileUri: {FileUri: class { isRemoteUri() {return false} }},
    picker: {DocumentSelectOptions: class {}, DocumentViewPicker: class {
      async select() {return s.selected.map(n => 'file://docs/' + n)}
    }},
    fs: {OpenMode: {}, open: async uri => handle(uri.split('/').at(-1)), stat: async () => stat,
      async close(file) {assert.ok(s.open.delete(file.fd))}},
    UploadSession: class {
      constructor(platform, parent, secret, current) {Object.assign(this, {platform, parent, current})}
      check() {if (this.stopped || !this.current()) throw new Error('stopped')}
      async checkAccount() {this.check()}
      async copyVacancy(name) {s.checks.push(name); return true}
      async directory(name) {this.check(); return {id: 'remote-' + name}}
      async verifyCompleted(name, bytes, identity, digest) {
        this.check()
        assert.deepEqual([bytes, identity], [8, 'remote-' + name])
        s.verified.push(name)
        await s.verifier?.verifyCompleted(name, bytes, identity, digest)
      }
      close() {this.stopped = true; this.unblock?.()}
    },
    async sendFile(session, file) {
      const name = file.name
      session.check()
      s.started.push(name)
      assert.ok(!s.running.has(name))
      s.running.set(name, session)
      s.peak = Math.max(s.peak, s.running.size)
      try {
        await new Promise(resolve => {session.unblock = resolve})
        session.check()
        if (s.failures.has(name)) throw new Error(s.failures.get(name))
        session.submitted = true
        if (s.uncertain.has(name)) throw new Error('reply')
        s.completed.push(name)
        return 'remote-' + name
      } finally {s.running.delete(name)}
    }
  })
  s.q = q
  s.context = context
  s.pick = async (platform, ...names) => {
    s.selected = names
    return q.pick(context, platform, '0', false, platform === 'ctfile' ? '1' : '')
  }
  s.source = name => ({
    name, bytes: 8, prepared: 0, disposed: 0, valid: () => true,
    async prepare() {this.prepared++; this.file = handle('private-cache'); return this.file},
    cancel() {}, async dispose() {assert.ok(!s.open.has(this.file.fd)); this.disposed++}
  })
  s.copy = (platform, ...sources) => q.copy(context, platform, '0', sources, platform === 'ctfile' ? '1' : '')
  s.folder = (name, count) => {
    let checking = false
    const parent = {name, identity:'', remote:'', async verify(check) {check()}}
    const files = Array.from({length:count}, (_, i) => ({
      parent, name:name + i, source:s.source(name + i), identity:'', remote:'',
      async verify(check) {
        check()
        assert.ok(!checking, 'the shared directory reader must stay single-flight')
        checking = true
        try { await Promise.resolve(); check() } finally { checking = false }
      }
    }))
    return {name, bytes:0, folder:true, valid:() => true, files, disposed:0,
      async scan() {return {directories:[parent], files, total:8 * count}},
      cancel() {}, async dispose() {this.disposed++}}
  }
  s.release = async (...names) => {
    for (const name of names) s.running.get(name).unblock()
    await tick()
  }
  return s
}

test('folder leaves rotate across groups under one live file budget including direct uploads', async () => {
  const s = setup()
  s.q.setConcurrency(2)
  await s.copy('quark', s.folder('a', 6))
  await tick()
  assert.deepEqual(s.started, ['a0', 'a1'])
  await s.copy('uc', s.folder('b', 4))
  await tick()
  assert.equal(s.started.length, 2)
  await s.release('a1')
  assert.deepEqual(s.started.slice(-1), ['b0'])
  await s.release('a0')
  assert.deepEqual(s.started.slice(-1), ['a2'])
  s.q.setConcurrency(4)
  await tick()
  assert.deepEqual([...s.running.keys()].sort(), ['a2', 'a3', 'b0', 'b1'])
  await s.pick('pan123', 'direct')
  await s.release('b1','b0')
  assert.ok(s.running.has('direct'))
  s.q.setConcurrency(1)
  await s.release('direct', 'b2', 'a3')
  assert.deepEqual([...s.running.keys()], ['a2'])
  while (s.running.size) {
    assert.equal(s.running.size, 1)
    await s.release(...s.running.keys())
  }
  assert.equal(new Set(s.completed).size, 11)
  assert.equal(s.peak, 4)
  assert.ok(s.q.rows().every(row => row.finished && row.done === row.total))
  assert.equal(s.open.size, 0)
})

test('one shared slot rotates prepared directories, newly queued copies and local batches in order', async () => {
  const s = setup()
  s.q.setConcurrency(1)
  await s.copy('uc', s.folder('a', 3))
  await tick()
  await s.copy('quark', s.folder('b', 3))
  await s.copy('baidu', s.source('c0'), s.source('c1'))
  await s.pick('pan123', 'd0', 'd1')
  await tick()
  for (const name of ['a0','b0','c0','d0','a1','b1','c1','d1','a2','b2']) {
    assert.deepEqual([...s.running.keys()], [name])
    await s.release(name)
  }
  assert.equal(s.peak, 1)
  assert.equal(s.completed.length, 10)
  assert.equal(s.open.size + s.q.transferring + s.q.active.size + s.q.waiting.length, 0)
})

test('a directory scan and an unknown share length both count against the shared budget', async () => {
  const s = setup()
  s.q.setConcurrency(2)
  const a = s.folder('a', 4)
  await s.copy('uc', a)
  await tick()
  let scanned = 0, probing = 0, unblock
  const b = s.folder('b', 1)
  const scan = b.scan
  b.scan = async () => {
    scanned++
    await new Promise(resolve => {unblock = resolve})
    return scan()
  }
  const probe = s.source('unknown')
  const prepare = probe.prepare.bind(probe)
  probe.bytes = 0
  probe.pendingLength = true
  probe.prepare = async (_, progress, rapid, accept) => {
    probing++
    accept(8)
    probe.bytes = 8
    probe.pendingLength = false
    return prepare()
  }
  await s.copy('quark', b)
  await s.copy('ctfile', probe)
  await tick()
  assert.equal(scanned + probing, 0)
  await s.release('a0')
  assert.equal(scanned, 1)
  assert.equal(probing, 0)
  assert.deepEqual([...s.running.keys()], ['a1'])
  await s.release('a1')
  assert.equal(probing, 1)
  assert.deepEqual([...s.running.keys()], ['unknown'])
  s.q.setConcurrency(1)
  unblock()
  await tick()
  assert.deepEqual([...s.running.keys()], ['unknown'])
  await s.release('unknown')
  while (s.running.size) {
    assert.equal(s.running.size, 1)
    await s.release(...s.running.keys())
  }
  assert.equal(s.completed.length, 6)
  assert.equal(s.peak, 2)
  assert.equal(s.open.size + s.q.transferring + s.q.active.size + s.q.waiting.length, 0)
})

test('new arrivals do not displace a waiting turn or load all queued folders at one slot', async () => {
  const s = setup()
  s.q.setConcurrency(1)
  const scanned = []
  for (const [platform, name] of [['uc','a'],['quark','b'],['pan123','c']]) {
    const dir = s.folder(name, 3)
    const scan = dir.scan
    dir.scan = async () => {scanned.push(name); return scan()}
    await s.copy(platform, dir)
  }
  await tick()
  await s.release('a0')
  await s.pick('baidu','later')
  await s.release('b0')
  assert.deepEqual(s.started, ['a0','b0','a1'])
  assert.deepEqual(scanned, ['a','b'])
  await s.release('a1')
  assert.deepEqual([...s.running.keys()], ['later'])
  const paused = s.q.rows().find(row => row.name === 'b')
  s.q.pause(paused.id)
  while (s.running.size) await s.release(...s.running.keys())
  assert.deepEqual(scanned, ['a','b','c'])
  assert.deepEqual(s.completed, ['a0','b0','a1','later','a2','c0','c1','c2'])
  assert.ok(s.q.rows().find(row => row.id === paused.id).retryable)
  assert.equal(s.open.size + s.q.transferring + s.q.active.size + s.q.waiting.length, 0)
})

test('an empty or cancelled scan returns its slot only after its reader closes', async () => {
  for (const cancel of [false, true]) {
    const s = setup()
    s.q.setConcurrency(1)
    let finish, closed
    const dir = s.folder('empty', 0)
    const scan = dir.scan
    dir.scan = async () => {await new Promise(resolve => {finish = resolve});return scan()}
    dir.dispose = async () => {await new Promise(resolve => {closed = resolve})}
    await s.copy('uc', dir)
    await tick()
    if (cancel) s.q.remove(s.q.rows()[0].id)
    await s.pick('baidu','next')
    finish()
    await tick()
    assert.equal(s.running.size, 0)
    closed()
    await tick()
    assert.deepEqual(s.started, ['next'])
    await s.release('next')
    assert.equal(s.open.size + s.q.transferring + s.q.active.size + s.q.waiting.length, 0)
  }
})

test('an ordinary child failure drains the rest and explicit retry verifies rather than rewrites all receipts', async () => {
  const s = setup()
  const folder = s.folder('file', 5)
  s.failures.set('file0','network')
  s.failures.set('file3','checksum')
  await s.copy('uc', folder)
  await tick()
  while (s.running.size) await s.release(...s.running.keys())
  const [failed] = s.q.rows()
  assert.deepEqual([failed.retryable,failed.completed,failed.done,failed.total], [true,3,24,40])
  assert.equal(folder.disposed, 1)
  s.failures.clear()
  s.q.start(failed.id)
  await tick()
  assert.deepEqual(s.verified, ['file1','file2','file4'])
  assert.deepEqual([...s.running.keys()], ['file0','file3'])
  await s.release('file0','file3')
  const [finished] = s.q.rows()
  assert.ok(finished.finished && finished.done === 40 && finished.completed === 5)
  assert.equal(new Set(s.completed).size, 5)
  assert.equal(s.completed.length, 5)
  assert.equal(s.open.size, 0)
})

test('a retried share folder checks confirmed child digests before sending any pending files', async () => {
  const s = setup()
  const folder = s.folder('share', 2)
  s.failures.set('share1', 'network')
  await s.copy('uc', folder)
  await tick()
  await s.release('share0', 'share1')
  const [failed] = s.q.rows()
  assert.ok(failed.retryable && failed.completed === 1)
  const source = folder.files[0].source
  assert.equal(source.origin, undefined)
  source.verifiedDigest = '1'.repeat(32)
  const {UploadSession} = loadDrive(['uploads/UploadSession.ets'], ['UploadSession'])
  s.verifier = Object.assign(Object.create(UploadSession.prototype), {
    platform: 'uc', check() {},
    async list() {return [{id:'remote-share0', name:'share0', folder:false, bytes:8, md5:'2'.repeat(32)}]}
  })
  s.failures.clear()
  s.q.start(failed.id)
  await tick()
  assert.deepEqual(s.verified, ['share0'])
  assert.deepEqual(s.started, ['share0', 'share1'])
  assert.equal(s.q.rows()[0].error, 'replaced')
  assert.equal(s.open.size + s.q.transferring + s.q.active.size + s.q.waiting.length, 0)
})

test('a 3000-item drive batch is queued independently from the local document picker limit', async () => {
  const s = setup()
  const copies = Array.from({length:3000}, (_, i) => s.source('copy-' + i))
  await assert.rejects(s.pick('quark', ...copies.slice(0,501).map(item=>item.name)), /tree/)
  await assert.rejects(s.copy('quark', ...copies, s.source('one-too-many')), /copy-limit/)
  assert.equal(s.q.rows().length, 0)
  assert.equal(await s.copy('quark', ...copies), 3000)
  await tick()
  assert.equal(s.q.rows().length, 3000)
  assert.deepEqual(s.started, ['copy-0','copy-1','copy-2'])
  s.revoked.add('quark')
  s.watch()
  await tick()
  assert.equal(s.running.size + s.open.size + s.completed.length, 0)
  assert.ok(copies.slice(3).every(item=>!item.prepared))
})

test('uploads and relays share three slots, grow live to eight and drain without cancelling accepted work', async () => {
  const s = setup()
  const copies = Array.from({length: 7}, (_, i) => s.source('copy' + i))
  assert.equal(await s.pick('quark', 'local1', 'local2'), 2)
  assert.equal(await s.copy('quark', ...copies), 7)
  await tick()
  assert.equal(s.running.size, 3)
  assert.deepEqual(s.checks, ['copy0'])
  assert.equal(copies[1].prepared, 0)
  s.q.setConcurrency(8)
  await tick()
  assert.equal(s.running.size, 8)
  assert.equal(s.peak, 8)
  assert.equal(copies[6].prepared, 0)
  s.q.setConcurrency(1)
  await s.release(...Array.from(s.running.keys()).filter(name => name !== 'local1'))
  assert.deepEqual([...s.running.keys()], ['local1'])
  assert.equal(copies[6].prepared, 0)
  await s.release('local1')
  assert.deepEqual([...s.running.keys()], ['copy6'])
  await s.release('copy6')
  assert.ok(s.q.rows().every(row => row.finished && row.completed === 1))
  assert.ok(copies.every(source => source.prepared === 1 && source.disposed === 1))
  assert.equal(s.open.size, 0)
})

test('independent targets admit multiple files across 17 adapters, isolating the fixed Lanzou form id', async () => {
  for (const platform of ['quark', 'uc', 'baidu', 'aliyun', 'pan123', 'ctfile', 'lanzou', 'c139', 'pan115',
    'xunlei', 'pikpak', 'guangya', 'wopan', 'ilanzou', 'feijipan', 'tianyi', 'weiyun']) {
    const s = setup()
    await s.copy(platform, s.source('file1'), s.source('file2'))
    await tick()
    assert.equal(s.running.size, platform === 'lanzou' ? 1 : 2, platform)
    await s.release('file1')
    await s.release('file2')
    assert.deepEqual(s.completed, ['file1', 'file2'], platform)
    assert.equal(s.open.size, 0)
  }
})

test('a queued folder blocks overlapping writes in order, without stalling other destinations', async () => {
  const s = setup()
  let finish, scanning = false
  const folder = {name:'directory', folder:true, bytes:0, valid:() => true, cancel() {}, async dispose() {},
    async scan() {
      scanning = true
      await new Promise(resolve => {finish = resolve})
      throw new Error('copy-changed')
    }}
  await s.copy('quark', s.source('earlier'), folder, s.source('later'))
  await s.pick('uc', 'other')
  await tick()
  assert.deepEqual([...s.running.keys()].sort(), ['earlier', 'other'])
  assert.ok(!scanning)
  await s.release('earlier')
  assert.ok(scanning)
  assert.deepEqual([...s.running.keys()], ['other'])
  finish()
  await tick()
  await s.release('later', 'other')
  assert.ok(!s.q.rows().some(row => row.active))
  assert.equal(s.open.size, 0)
})

test('a revoked copy and a manually paused upload never acquire new slots on foreground return', async () => {
  const s = setup()
  const selected = s.source('selected')
  await s.copy('quark', selected)
  await s.pick('uc', 'manual', 'restored')
  await tick()
  s.q.pause(s.q.rows().find(row => row.name === 'manual').id)
  s.revoked.add('quark')
  s.watch()
  s.lifecycle.onApplicationBackground()
  await tick()
  s.q.setConcurrency(8)
  assert.equal(s.running.size, 0)
  assert.equal(selected.disposed, 1)
  s.lifecycle.onApplicationForeground()
  await tick()
  assert.deepEqual([...s.running.keys()], ['restored'])
  await s.release('restored')
  assert.deepEqual(s.completed, ['restored'])
  assert.equal(s.open.size, 0)
})

test('NFC aliases share one name lock across uploads and copies, including an uncertain write after removal', async () => {
  const s = setup()
  const name = 'Éxample.txt', alias = 'e\u0301XAMPLE.TXT'
  s.uncertain.add(name)
  await s.copy('baidu', s.source(name), s.source('other'))
  await tick()
  await assert.rejects(s.pick('baidu', alias), /repeat/)
  await s.release('other', name)
  const row = s.q.rows().find(item => item.name === name)
  assert.ok(row.uncertain)
  s.q.remove(row.id)
  await assert.rejects(s.pick('baidu', alias), /pending/)
  assert.deepEqual(s.completed, ['other'])
  assert.equal(s.open.size, 0)
})

test('a delayed free-space snapshot cannot count bytes already written by a concurrent relay twice', async () => {
  const mib = 1024 * 1024, amount = 40 * mib
  let free = 90 * mib, release, delay = false, folders = 0
  const {CopyCache} = loadDrive(['copy/CopyCache.ets'], ['CopyCache'], {
    statfs: {async getFreeSize() {
      const before = free
      if (delay) await new Promise(resolve => { release = resolve })
      return before
    }},
    fs: {OpenMode: {}, async listFile() {return []},
      async mkdtemp(template) {folders++; return template.replace('XXXXXX', 'A12xyz')},
      async lstat() {return {ino: 1n, isDirectory: () => true, isSymbolicLink: () => false}},
      async open() {return {fd: 1}},
      async stat() {return {ino: 2n, size: 0, isFile: () => true, isSymbolicLink: () => false}}}
  })
  const first = new CopyCache('/cache'), second = new CopyCache('/cache')
  await first.create(amount)
  delay = true
  const pending = second.create(amount)
  await tick()
  free -= amount
  first.consumed(amount)
  first.release()
  delay = false
  release()
  await assert.rejects(pending, /copy-space/)
  assert.equal(folders, 1)
  // A fresh read now has enough room for a smaller file and the 32 MiB reserve.
  await second.create(18 * mib)
  second.release()
  assert.equal(folders, 2)
})

test('local and copy destinations stay bound to their selected account and vanish on removal',async()=>{
  for(const copying of [false,true]){
    const s=setup()
    const path=[{id:'65',name:'Docs',folder:true,grant:'do not retain',download:'private',thumbnail:'untrusted'}]
    const title='chosen.bin'
    s.selected=[title]
    if(copying)await s.q.copy(s.context,'quark','65',[s.source(title)],'',undefined,path)
    else await s.q.pick(s.context,'quark','65',false,'',path)
    await tick()
    const row=s.q.rows()[0]
    const target=s.q.location(row.id)
    assert.equal(row.ownerId,'account')
    assert.equal(target.path[0].id,'65')
    assert.ok(!/private|retain|untrusted/.test(JSON.stringify(target)))
    path[0].name='changed'
    assert.equal(target.path[0].name,'Docs')
    await s.release(title)
    assert.equal(s.q.location(row.id),target)
    s.owner='other'
    assert.equal(s.q.location(row.id),undefined)
    s.owner='account'
    s.q.remove(row.id)
    assert.equal(s.q.location(row.id),undefined)
  }
})

test('resume all queues only the chosen pending items once and never replays uncertain receipts',async()=>{
  const s=setup()
  s.q.setConcurrency(4)
  s.failures.set('bad','network')
  s.uncertain.add('unknown')
  await s.pick('quark','bad','no','done','unknown')
  await tick()
  const id=name=>s.q.rows().find(r=>r.name===name).id
  s.q.pause(id('no'))
  await s.release('bad','done','unknown')
  assert.equal(s.q.rows().find(r=>r.name==='unknown').uncertain,true)
  const ids=['bad','unknown','done','bad'].map(id)
  await s.q.resumeAll(ids,()=>false)
  await s.q.resumeAll(ids,()=>true)
  await tick()
  assert.deepEqual([...s.running.keys()],['bad'])
  await s.release('bad')
  assert.equal(s.started.length,5)
  assert.equal(s.q.rows().find(r=>r.name==='bad').retryable,true)
})

test('batch retry rechecks foreground and serializes dormant copies before each reopening',async()=>{
  const s=setup(),calls=[]
  const q=s.q
  q.context=s.context
  q.recovery={rows:()=>['x','y','z'].map(id=>({id,retryable:true}))}
  let valid=true
  q.reopen=async id=>{calls.push(id);await tick();valid=false}
  await Promise.all([q.resumeAll(['x','y'],()=>valid),q.resumeAll(['x','z'],()=>valid)])
  assert.deepEqual(calls,['x'])
  valid=true
  await q.resumeAll(['y'],()=>valid)
  assert.deepEqual(calls,['x','y'])
})
