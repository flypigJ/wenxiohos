import assert from 'node:assert/strict'
import { test } from 'node:test'
import { createHash } from 'node:crypto'
import { stripTypeScriptTypes } from 'node:module'
import { readFileSync } from 'node:fs'
const src = f => readFileSync(new URL('../entry/src/main/ets/' + f, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const code = ['transfers/TransferModel.ts','cloud/Capabilities.ts','cloud/Restore.ts','cloud/TemporaryDownload.ts',
  'cloud/TemporaryBook.ts'].map(src).join('\n')
const { TemporaryDirectory, TemporaryBook, validTemporary, Phase } = new Function('setTimeout',
  stripTypeScriptTypes(code, { mode: 'transform' }) +
  '\nreturn {TemporaryDirectory, TemporaryBook, validTemporary, Phase}')(fn => fn())
const digest = text => createHash('sha256').update(text).digest('hex')
const file = (id, folder, name, bytes=0) => ({ id, name, bytes, folder, download: '', modified: 10 })
const id = '01234567-89ab-4cde-9090-1234567890ab'
const init = platform => ({ id, platform, owner: 'local-user', created: 123456789, account: digest('user'),
  space: '', base: '', folder: '', copy: '', ready: false })
function setup(platform = 'quark') {
  let serial = 1
  const request = { platform, shareId: 'only-source', code:'secret1', token:'secret2', items:[file('remote',false,'private.txt',987)],
    parent: '', ancestors: [] }
  const record = init(platform)
  const state = { current: true, created: [], removed: [], snapshots: [], verify: [], writes:0 }
  const dir = new Map([['0', []], ['@spaces', [
    {...file('foreign:root',true,'他人'),space:true,readOnly:true}, {...file('my:root',true,'个人盘'),space:true}]],
    ['my:root', []]])
  const drive = {
    async list(k) { assert.ok(dir.has(k), k); return structuredClone(dir.get(k)) },
    async writeName(key,name,target,grant,created) {
      assert.equal(target,undefined)
      const n = String(++serial)
      const item = file(platform === 'baidu' ? (key === '0' ? '' : key) + '/' + name : n,true,name)
      if (platform === 'baidu') {
        if (key !== '0') assert.ok(grant)
        item.grant = n
      }
      state.created.push(item)
      dir.get(key).push(item)
      dir.set(item.id, [])
      if (!state.skipReceipt) created?.(state.conflict === state.created.length ? 'different' : item.grant || item.id)
    },
    async verifyDestination(key,grant) { assert.equal(platform,'baidu'); assert.ok(grant); state.verify.push(grant) },
    async restore(req,key) {
      state.writes++
      assert.equal(state.snapshots.length,1)
      assert.equal(state.snapshots[0].copy,'')
      if (platform === 'baidu') assert.equal(req.destinationId,state.created.at(-1).grant)
      const copy = file(platform === 'baidu' ? key + '/private.txt' : 'copy', false, 'private.txt', 987)
      if (platform === 'baidu') copy.grant = '9'
      dir.get(key).push(copy)
      state.copy = copy
      state.after?.()
      return [copy.grant || copy.id]
    },
    async remove([target]) {
      assert.equal(state.current,true)
      const parent = Array.from(dir.values()).find(rows => rows.some(row => row.id === target.id))
      assert.ok(parent)
      if (target.folder) assert.equal(dir.get(target.id).length,0)
      state.removed.push(target)
      parent.splice(parent.findIndex(row => row.id === target.id),1)
      state.onRemove?.()
    }
  }
  const manager = () => new TemporaryDirectory(record, drive, digest, () => state.current)
  const start = () => manager().create(request, row => state.snapshots.push(structuredClone(row)))
  return { state, drive, dir, record, request, start, manager, cleanup: () => manager().cleanup() }
}

for (const platform of ['quark','uc','baidu','pan123','c139','xunlei','guangya','aliyun','pikpak']) {
  test(platform + ' stages before restore, checks one exact copy, removes only the copy and empty private directory', async () => {
    const f = setup(platform)
    const result = await f.start()
    assert.equal(result.file.id,f.state.copy.id)
    assert.equal(result.path.at(-1).name,f.state.created.at(-1).name)
    assert.equal(f.state.writes,1)
    assert.equal(f.state.snapshots.length,2)
    assert.ok(validTemporary(f.record))
    assert.doesNotMatch(JSON.stringify(f.record),/secret|only-source|private\.txt|http|文析助手/)
    if (platform === 'aliyun') assert.equal(result.path[0].id,'my:root')
    if (platform === 'baidu') assert.ok(f.state.verify.length >= 4)
    await f.cleanup()
    await f.cleanup()
    assert.deepEqual(f.state.removed,[f.state.copy,f.state.created.at(-1)])
    if (['quark','uc','baidu'].includes(platform)) {
      assert.equal(f.dir.get('0')[0].name,'文析助手临时转存')
      assert.equal(f.dir.get(f.dir.get('0')[0].id).length,0)
    }
  })
}

test('never write for a forbidden original, ambiguous name, wrong platform or a fast-transfer bundle', async () => {
  for (const field of ['folder','restoreBlocked','downloadBlocked','readOnly','space','unsafe','other','fast']) {
    const f = setup()
    if (field === 'other') f.request.platform = 'uc'
    else if (field === 'fast') f.request.aliyunFast = true
    else if (field === 'unsafe') f.request.items[0].name = '../private'
    else f.request.items[0][field] = true
    await assert.rejects(f.start)
    assert.equal(f.state.created.length,0)
    assert.equal(f.state.writes,0)
  }
  const f = setup()
  f.dir.get('0').push(file('1',true,'文析助手临时转存'), file('2',true,'文析助手临时转存'))
  await assert.rejects(f.start)
  assert.equal(f.state.created.length,0)
})

test('cancellation, missing or wrong receipts, lost acknowledgements and size changes cannot authorize deletion', async () => {
  for (const failure of ['cancel','bad','none','timeout','size','many']) {
    const f = setup()
    const restore = f.drive.restore
    f.drive.restore = async (...args) => {
      const ids = await restore(...args)
      if (failure === 'cancel') f.state.current = false
      if (failure === 'bad') return ['wrong']
      if (failure === 'none') return []
      if (failure === 'many') return ['copy','other']
      if (failure === 'timeout') throw new Error('lost')
      if (failure === 'size') f.state.copy.bytes--
      return ids
    }
    await assert.rejects(f.start)
    f.state.current = true
    await assert.rejects(f.cleanup)
    assert.equal(f.state.writes,1)
    assert.deepEqual(f.state.removed,[])
  }
})

test('protect renamed, replaced, moved and edited files, foreign children, Baidu fs_id and the shared root', async () => {
  for (const change of ['renamed','replaced','edited','unknown','other','base','dir','baidu','account','stopped']) {
    const f = setup(change === 'baidu' ? 'baidu' : 'quark')
    const {state:s} = f
    await f.start()
    if (change === 'renamed') s.copy.name = 'new'
    if (change === 'replaced') s.copy.id = 'new'
    if (change === 'edited') s.copy.modified++
    if (change === 'unknown') f.record.copy = ''
    if (change === 'other') f.dir.get(s.created.at(-1).id).push(file('other',false,'extra'))
    if (change === 'base') s.created[0].id = 'other'
    if (change === 'dir') s.created[1].id = 'other'
    if (change === 'baidu') s.copy.grant = '83'
    if (change === 'account') f.record.account = digest('other')
    if (change === 'stopped') s.current = false
    await assert.rejects(f.cleanup)
    assert.equal(s.removed.length,0,change)
  }
})

test('after file removal recheck emptiness and account before folder deletion', async () => {
  for (const stopped of [true,false]) {
    const f = setup()
    await f.start()
    f.state.onRemove = () => {
      if (stopped) f.state.current = false
      else f.dir.get(f.state.created.at(-1).id).push(file('extra',false,'added.txt'))
    }
    await assert.rejects(f.cleanup)
    assert.deepEqual(f.state.removed,[f.state.copy])
  }
})

test('durability failure stops restore before a file is sent, even when the private folder was created', async () => {
  const f = setup()
  const run = f.manager()
  await assert.rejects(run.create(f.request, () => { throw new Error('disk') }),/disk/)
  await assert.rejects(run.create(f.request, () => {}))
  assert.equal(f.state.writes,0)
})

test('startup, enqueue, pause, retry, completion and explicit removal use durable queue snapshots only', async () => {
  const f = setup()
  await f.start()
  for (const done of [Phase.Done,'delete']) {
    let snap = []
    const db = new TemporaryBook([], rows => { snap = structuredClone(rows) })
    assert.throws(() => db.hold(id))
    db.saved([])
    db.hold(id)
    for (const row of f.state.snapshots) db.stage(row)
    db.saved([])
    assert.equal(db.pending().length,0)
    const item = { temporary:id, phase:Phase.Ready, tid:'t1', file:'t1_original', platform:'quark',
      owner:'local-user', total:987, received:987, expectedSize:987 }
    db.saved([item])
    db.release(id)
    assert.equal(db.pending().length,0)
    const reopened = new TemporaryBook(snap, rows => { snap = structuredClone(rows) })
    assert.equal(reopened.pending().length,0)
    for (const phase of [Phase.Ready,Phase.Running,Phase.Waiting,Phase.Paused,Phase.Failed,Phase.Lost,Phase.Invalid]) {
      item.phase = phase
      reopened.saved([item])
      assert.equal(reopened.pending().length,0)
      item.phase = Phase.Done
      assert.equal(reopened.pending().length,0)
    }
    item.phase = done
    reopened.saved(done === 'delete' ? [] : [item])
    const row = reopened.pending()[0]
    assert.equal(row.id,id)
    reopened.forget(row)
    assert.deepEqual(snap,[])
  }
  assert.throws(() => new TemporaryBook([{ ...f.record, account:'token' }], () => {}))
  assert.throws(() => new TemporaryBook([f.record, f.record], () => {}))
})

test('a missing or incomplete queue on any cold start cannot release an active copy', async () => {
  const f = setup()
  await f.start()
  const item = {temporary:id, phase:Phase.Done,tid:'t1',file:'t1_original',platform:'quark',owner:'local-user',received:987,total:987}
  for(const rows of [[],[{...item,file:''}],[{...item,owner:'wrong'}],[{...item,received:0}],[{...item,phase:Phase.Invalid}]]) {
    let snap = [f.record]
    for(let i=0;i<3;i++) {
      const db = new TemporaryBook(snap,next => {snap=structuredClone(next)})
      db.saved(rows)
      assert.equal(db.pending().length,0)
    }
  }
})

test('a matched GCID or original MD5 never grants permission to remove a file without its destination ID',async()=>{
  for(const p of ['pikpak','guangya']){
    const f=setup(p)
    const identity=p==='pikpak'?{contentRevision:'gcid:'+'ab'.repeat(20)}:{md5:'cd'.repeat(16)}
    Object.assign(f.request.items[0],identity)
    const restore=f.drive.restore
    f.drive.restore=async(...args)=>{
      await restore(...args)
      Object.assign(f.state.copy,identity)
      return []
    }
    await f.start()
    assert.equal(f.record.copy,'')
    await assert.rejects(f.cleanup)
    assert.deepEqual(f.state.removed,[])
  }
})

test('a file in an empty temporary folder is not a deletion receipt for providers with missing destination IDs', async () => {
  for(const p of ['guangya','pikpak','pan123','aliyun','baidu']){
    const f = setup(p)
    const restore = f.drive.restore
    f.drive.restore = async (...args) => {
      await restore(...args)
      f.state.copy.id = 'same-name-arrived-elsewhere'
      return p === 'pan123' ? [''] : []
    }
    await f.start()
    assert.equal(f.record.copy,'')
    await assert.rejects(f.cleanup)
    assert.deepEqual(f.state.removed,[])
  }
})

test('a listed name is not the identity of a just-created directory on any temporary route',async()=>{
  for(const platform of ['quark','uc','baidu','aliyun','pan123','c139','guangya','xunlei','pikpak']){
    for(const skip of [true,false]){
      const f=setup(platform)
      f.state.skipReceipt=skip
      f.state.conflict=['quark','uc','baidu'].includes(platform)?2:1
      await assert.rejects(f.start(),/未确认/,platform)
      assert.equal(f.state.writes,0)
      assert.equal(f.state.snapshots.length,0)
      assert.deepEqual(f.state.removed,[])
    }
  }
})

test('only a matching live task can lend its original back to the player, once per hold',async()=>{
  const f=setup()
  await f.start()
  const record=f.state.snapshots.at(-1)
  const db=new TemporaryBook([],()=>{})
  db.saved([])
  db.hold(id)
  for(const row of f.state.snapshots) db.stage(row)
  const task={temporary:id,phase:Phase.Paused,tid:'t1',file:'t1_original',platform:'quark',
    owner:'local-user',total:987,received:123,expectedSize:987}
  db.saved([{...task,owner:'other'}])
  db.release(id)
  assert.equal(db.reclaim(record),false)
  db.saved([task])
  assert.equal(db.reclaim({...record,copy:'wrong'}),false)
  assert.equal(db.reclaim(record),true)
  assert.equal(db.reclaim(record),false)
  db.saved([{...task,phase:Phase.Done,received:987}])
  assert.equal(db.pending().length,0)
  db.release(id)
  assert.equal(db.pending().length,1)
  assert.equal(db.reclaim(record),false)
})
