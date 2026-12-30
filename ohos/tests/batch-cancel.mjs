// In-memory directory, account and queue fixtures. No network, filesystem
// downloads or device sessions are used.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const source = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const page = source('cloud/CloudPanel.ets')
const panel = ['previous', 'stopBatch', 'finishScan', 'downloadBatch', 'favoriteLocation', 'savedKeys', 'locateFavorite'].map(name => {
  const index = page.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(index >= 0, name)
  return page.slice(index, page.indexOf('\n  }', index) + 4)
}).join('\n')
const original = source('cloud/Original.ets')
const start = original.indexOf('async function originalFile(')
assert.ok(start >= 0)
const factory = new Function('AccountStore', 'createAdapter', 'ShareSession', 'DriveLogin', 'Queue', 'util',
  'touchFeedback', 'downloadRefresh', 'kind', 'rcp', 'accountCookie', 'driveLength', 'hostOf',
  stripTypeScriptTypes([
    source('cloud/Files.ts'), source('cloud/DirectorySearchModel.ts'), source('cloud/ContentLinks.ts'), source('cloud/WebDisk.ets'), source('cloud/FileFavorites.ets'),
    source('cloud/Personal.ets'), source('cloud/Capabilities.ts'), source('cloud/ShareDownload.ets'), source('transfers/Folder.ts'), original.slice(start, original.indexOf('\n}', start) + 2),
    'class Panel {\n' + panel + '\n}'
  ].join('\n'), { mode: 'transform' }) + '\nreturn {Panel, Personal, FileFavorites}')

const file = { id: 'item', folder: false, name: 'a.bin', bytes: 9, download: '' }
const dir = { id: 'dir', folder: true, name: 'D', bytes: 0, download: '' }
const gate = () => {
  let open
  const wait = new Promise(resolve => { open = resolve })
  return { wait, open }
}
function fixture(platform = 'xunlei', share = false, transport = {}) {
  const state = { reads: [], sessions: [], tasks: [], summaries: [], effects: [], serial: 0, version: 1 }
  const watching = () => {
    const v = state.version
    return () => v === state.version
  }
  const login = { platform, access: 'mock' }
  const store = { watching, ownerId: () => '', knownWeb: () => false, valid: candidate => candidate === login && state.version === 1,
    downloadOwner: async () => 'owner' }
  function adapter(auth) {
    assert.equal(auth, login)
    const handle = {
      closed: 0, pages: [],
      close() { this.closed++ },
      async list(id) {
        this.pages.push(id)
        return state.list ? state.list(this, id) : [file]
      },
      async direct(row) { return state.direct ? state.direct(this, row) : 'https://invalid.test/item' },
      downloadHeaders() { return {} }
    }
    state.reads.push(handle)
    return handle
  }
  class ShareSession {
    constructor() { state.sessions.push(this); this.closed = 0 }
    fork() { return new ShareSession() }
    cancel() { this.closed++ }
    usesAccount() { return false }
    async prepareDownload(parent, selected) { return state.prepare ? state.prepare(this, selected) : selected }
    async direct() { return { url: 'https://invalid.test/share', headers: {}, bytes: state.bytes } }
    async list(id) { return state.list ? state.list(this,id) : [file] }
  }
  const queue = {
    options: () => ({ quarkGuest: true, temporaryShares: true, quarkFast: false }),
    async saveEmptyFolders(paths,valid,destination) {
      assert.equal(valid(),true)
      if (state.createDirectories) return state.createDirectories(paths,valid,destination)
      state.folders=paths
    },
    async pickFolder(valid) { state.picks = (state.picks ?? 0) + 1; return state.pick?.(valid) },
    async closeFolder(id) { (state.closedFolders ??= []).push(id) },
    async planOriginal(...args) {
      const plan = args[3] ? state.plan : state.singlePlan
      return plan ? plan(...args) : false
    },
    async add(url, name, headers, batch, bytes, platform, owner, current, ...tail) {
      if (tail[5]) (state.destinations ??= []).push(tail[5])
      if (state.create) await state.create()
      if (!current()) throw new Error('已停止')
      state.tasks.push({ name, batch, owner, bytes, headers })
      if (state.tick) await state.tick()
    },
    finishBatch(id, result) {
      const saved = state.persist?.(result)
      if (result.added || saved === false) state.summaries.push({ id, ...result })
      return saved !== false
    }
  }
  const { Panel, Personal, FileFavorites } = factory(store, adapter, ShareSession,
    { expired: error => /登录已过期/.test(error.message) }, queue,
    { generateRandomUUID: () => '00000000-0000-0000-0000-' + String(++state.serial).padStart(12, '0') },
    () => state.effects.push('haptic'), () => undefined, () => 'file', transport.rcp, transport.accountCookie,
    transport.driveLength, url => new URL(url).hostname)
  const account = share ? undefined : transport.rcp ? new Personal(platform, undefined, 'pinned') : new Personal(platform, login)
  const model = Object.assign(new Panel(), {
    account, drive: !!account, session: share ? new ShareSession() : undefined,
    link: { platform, label: '网盘' }, stack: [], listingCurrent: watching(),
    picking: true, chosen: [dir.id], scanning: false,
    toast(message) { state.effects.push(message) },
    expired() { state.effects.push('expired') },
    requestLogin() { state.effects.push('login') }
  })
  return { state, model, FileFavorites }
}

test('Quark cancels the actual scan transport, retaining the original pinned browser account', async () => {
  const started = gate(), next = gate(), requests = [], cancelled = [], pins = []
  const rcp = {
    Request: class { constructor(url) { this.dir = new URL(url).searchParams.get('pdir_fid') } },
    createSession: () => ({
      async fetch(req) {
        this.dir = req.dir
        requests.push(req.dir)
        if (req.dir === dir.id) { started.open(); await next.wait }
        const list = req.dir === dir.id ? Array.from({ length: 100 }, (_, i) => ({ fid: String(i) })) : []
        return { statusCode: 200, toString: () => JSON.stringify({ status: 200, code: 0, data: { list } }) }
      },
      close() {}, cancel() { cancelled.push(this.dir) }
    })
  }
  const { model, state } = fixture('quark', false, {
    rcp, accountCookie: async (origin, pin) => { pins.push(pin); return 'pinned' }
  })
  const scan = model.downloadBatch([dir])
  await started.wait
  model.stopBatch()
  assert.deepEqual(cancelled, [dir.id])
  assert.equal(model.scanning, false)
  assert.deepEqual(await model.account.list('0'), [])
  next.open()
  await scan
  assert.deepEqual(requests, [dir.id, '0'])
  assert.deepEqual(pins, ['pinned', 'pinned', 'pinned'])
  assert.equal(state.tasks.length, 0)
})

test('stop interrupts personal pagination immediately and never closes the browsing handle', async () => {
  const { model, state } = fixture()
  const started = gate(), next = gate()
  state.list = async reader => {
    started.open()
    await next.wait
    if (!reader.closed) reader.pages.push('next-page')
    return [file]
  }
  const pending = model.downloadBatch([dir])
  await started.wait
  assert.equal(model.previous(false), true)
  assert.equal(model.scanning, false)
  assert.equal(model.job, undefined)
  assert.equal(state.reads[0].closed, 0)
  assert.equal(state.reads[1].closed, 1)
  next.open()
  await pending
  assert.deepEqual(state.reads[1].pages, [dir.id])
  assert.equal(state.reads[1].closed, 1)
  assert.deepEqual(state.effects, [])
  assert.deepEqual(state.tasks, [])
  assert.deepEqual(model.chosen, [dir.id])
  state.list = undefined
  assert.deepEqual(await model.account.list('0'), [file])
})

test('a late share listing cannot dismiss a replacement scan or prompt for login', async () => {
  const { model, state } = fixture('quark', true)
  const first = gate(), second = gate()
  state.prepare = async (session, selected) => {
    if (session === state.sessions[1]) {
      await first.wait
      session.loginRequired = true
      throw new Error('登录已过期')
    }
    await second.wait
    return selected
  }
  const old = model.downloadBatch([dir])
  model.stopBatch()
  const fresh = model.downloadBatch([file])
  const secondJob = model.job
  first.open()
  await old
  assert.equal(model.scanning, true)
  assert.equal(model.job, secondJob)
  assert.deepEqual(state.sessions.map(s => s.closed), [0, 1, 0])
  assert.deepEqual(state.effects, [])
  second.open()
  await fresh
  assert.equal(state.tasks.length, 1)
  assert.equal(state.tasks[0].owner, '')
  assert.deepEqual(state.sessions.map(s => s.closed), [0, 1, 1])
})

test('stop before reservation discards the late ticket, stop after commit keeps only the accepted task', async () => {
  for (const stage of ['create', 'tick']) {
    const { model, state } = fixture()
    const started = gate(), next = gate()
    state.list = async () => [file, { ...file, id: 'two', name: 'b.bin' }]
    state[stage] = async () => { started.open(); await next.wait }
    const pending = model.downloadBatch([dir])
    await started.wait
    model.stopBatch()
    next.open()
    await pending
    assert.equal(model.job, undefined)
    assert.equal(state.tasks.length, stage === 'tick' ? 1 : 0)
    assert.equal(state.summaries.length, state.tasks.length)
    if (state.tasks.length) {
      assert.equal(state.tasks[0].owner, 'owner')
      assert.equal(state.summaries[0].id, state.tasks[0].batch.id)
      assert.equal(state.summaries[0].stopped, true)
    }
    assert.deepEqual(state.effects, [])
  }
})

test('reject a changed login both before opening a personal reader and while resolving a direct link', async () => {
  const { model, state } = fixture()
  const started = gate(), next = gate()
  state.direct = async () => { started.open(); await next.wait; return 'https://invalid.test/late' }
  const old = model.downloadBatch([file])
  await started.wait
  state.version++
  next.open()
  await old
  assert.equal(model.scanning, false)
  assert.deepEqual(state.reads.map(r => r.closed), [0, 1])
  assert.deepEqual(state.effects, [])
  assert.throws(() => model.account.forkReader(), /登录状态/)
  await model.downloadBatch([file])
  assert.equal(state.reads.length, 2)
  assert.deepEqual(state.tasks, [])
})

test('a cancelled personal direct request cannot close a second reader or expire the browsing account', async () => {
  const { model, state } = fixture()
  const first = gate(), second = gate(), start = gate(), restart = gate()
  state.direct = async reader => {
    if (reader === state.reads[1]) {
      start.open()
      await first.wait
      throw new Error('登录已过期')
    }
    restart.open()
    await second.wait
    return 'https://invalid.test/new'
  }
  const old = model.downloadBatch([file])
  await start.wait
  model.stopBatch()
  const newer = model.downloadBatch([file])
  await restart.wait
  first.open()
  await old
  assert.equal(model.scanning, true)
  assert.deepEqual(state.reads.map(r => r.closed), [0, 1, 0])
  assert.deepEqual(state.effects, [])
  second.open()
  await newer
  assert.equal(state.tasks.length, 1)
  assert.equal(state.tasks[0].bytes, file.bytes)
  assert.deepEqual(state.reads.map(r => r.closed), [0, 1, 1])
  assert.deepEqual(state.reads[2].pages, [])
})

test('fresh directory grants must match the selected file and its original version', async () => {
  for (const patch of [{}, { contentRevision: 'v2' }, { downloadBlocked: true }, { bytes: 7 }]) {
    const { model, state } = fixture('wopan')
    model.stack = [dir]
    const selection = { ...file, contentRevision: 'v1', grant: 'old' }
    state.list = async () => [{ ...selection, grant: 'fresh', ...patch }]
    let sent
    state.direct = async (reader, row) => { sent = row.grant; return 'https://invalid.test/fresh' }
    await model.downloadBatch([selection])
    const changed = Object.keys(patch).length > 0
    assert.deepEqual(state.reads[1].pages, [dir.id])
    assert.equal(sent, changed ? undefined : 'fresh')
    assert.equal(state.tasks.length, changed ? 0 : 1)
    assert.deepEqual(state.reads.map(r => r.closed), [0, 1])
  }
})

test('a fresh reader must reopen the exact album or family path, never the default drive', async () => {
  for (const platform of ['aliyun', 'c139']) {
    for (const changed of [true, false]) {
      const { model, state } = fixture(platform)
      const spaceId = platform === 'aliyun' ? 'album:root' : '@c139:family'
      const root = { ...dir, id: spaceId, spaceId, space: true, readOnly: true }
      const child = { ...dir, id: spaceId + ':d:5', spaceId, readOnly: true }
      const entry = { ...file, id: spaceId + ':f:7', spaceId, readOnly: true }
      model.stack = [root, child]
      state.list = async (reader, id) => {
        if (id === '@spaces') return [{ ...root, spaceId: changed ? 'other' : spaceId }]
        if (id === root.id) return [child]
        if (id === child.id) return [entry]
        throw new Error('unexpected parent')
      }
      await model.downloadBatch([entry])
      assert.deepEqual(state.reads[1].pages, changed ? ['@spaces'] : ['@spaces', root.id, child.id])
      assert.equal(state.tasks.length, changed ? 0 : 1)
    }
  }
})

test('a share ticket can supply an authoritative size when the directory had an estimate', async () => {
  const { model, state } = fixture('quark', true)
  state.bytes = 132
  await model.downloadBatch([{ ...file, exactBytes: false }])
  assert.equal(state.tasks[0].bytes, state.bytes)
})

test('CTFile changes of default workspace cannot reuse IDs from a different read-only space', async () => {
  let space = '1'
  const calls = []
  const rcp = {
    Request: class { constructor(url) { this.path = new URL(url).pathname } },
    createSession: () => ({
      async fetch(req) {
        calls.push(req.path)
        const data = req.path.endsWith('exchange-token') ? { token: 'session', userid: '7' } :
          req.path.endsWith('workspace/manage/list') ? { workspaces: [{ id: space, owner_id: '8', read_only: 1 }] } :
          req.path.endsWith('browse/list') ? { results: [{ fid: 'f5', name: 'doc', size: 9 }], totalNum: 1 } :
          { downurl: 'https://invalid.test/item' }
        return { statusCode: 200, toString: () => JSON.stringify({ code: 200, data }) }
      },
      close() {}
    })
  }
  const { model, state, FileFavorites } = fixture('ctfile', false, { rcp, accountCookie: async () => 'pinned' })
  await model.account.connect()
  const [before] = await model.account.list('0')
  assert.equal(before.spaceId, '1')
  assert.equal(model.account.uploadSpace(), '')
  await model.downloadBatch([before])
  assert.equal(state.tasks.length, 1)
  assert.equal(state.tasks[0].headers['Referer'], 'https://www.ctfile.com/')
  assert.match(state.tasks[0].headers['User-Agent'], /Win64/)
  assert.deepEqual(Object.keys(state.tasks[0].headers).sort(), ['Referer','User-Agent'])
  space = '2'
  await model.downloadBatch([before])
  assert.equal(state.tasks.length, 1)
  assert.ok(calls.at(-1).endsWith('workspace/manage/list'))
  const other = model.account.forkReader()
  await assert.rejects(other.connect(), /存储空间不可用/)
  assert.equal(other.readWorkspace(), '')
  await other.connect(false, '2')
  const [after] = await other.list('0')
  assert.equal(after.spaceId, '2')
  await assert.rejects(other.direct(before), /空间/)
  assert.equal(calls.filter(path => path.endsWith('fetch-url')).length, 1)

  // Old favorites predate the read-only flag and the workspace column.
  const owned = {...before,readOnly:false}
  let raw = JSON.stringify([{ id: '11111111-1111-1111-1111-111111111111', path: [],
    file: { ...owned, spaceId: undefined }, note: 'legacy', createdAt: 1 }])
  const shelf = new FileFavorites('ctfile', { valid: () => true, records: async change => {
    if (change) raw = change(raw)
    return raw
  } })
  assert.equal(before.readOnly,true)
  await assert.rejects(shelf.save([],before),/无法收藏/)
  const savedFiles = await shelf.save([], owned)
  assert.equal(savedFiles.length, 2)
  assert.equal(savedFiles[1].note, 'legacy')
  assert.equal(shelf.locate(savedFiles[0], [owned]), owned)
  assert.equal(shelf.locate(savedFiles[0], [before]), undefined)
  assert.equal(shelf.locate(savedFiles[0], [after]), undefined)
  assert.equal(shelf.locate(savedFiles[1], [after]), undefined)
  Object.assign(model, { mode: '收藏', sheetVisible: true, shelf, savedFiles, favoritesReady: true, readOnly: () => false, parent: () => '0' })
  assert.deepEqual(model.savedKeys(), ['f:' + before.id])
  model.account = other
  assert.deepEqual(model.savedKeys(), [])
  const tried=[]
  model.closeSheet=()=>{model.sheetVisible=false}
  model.switchWorkspace=async id=>{tried.push(id);return false}
  for (const saved of savedFiles) {
    model.sheetVisible=true
    await model.locateFavorite(saved.id)
  }
  assert.deepEqual(tried,['1'])
  assert.equal(model.account.readWorkspace(),'2')
  assert.equal(state.tasks.length,1)
})

test('a KiB directory estimate never enters the transfer queue as a byte count',async()=>{
  for (const bytes of [undefined, 33554320]) {
    const {model,state}=fixture('ilanzou',false,{driveLength:async(url,headers,wifi,active)=>{
      assert.equal(active(),true)
      return bytes
    }})
    await model.downloadBatch([{...file,id:'f:2',bytes:33554432,exactBytes:false}])
    assert.equal(state.tasks.length,1)
    assert.equal(state.tasks[0].bytes,bytes??0)
  }
})

for(const share of [false,true]) test((share?'share':'drive')+' search hits use live parents and one collision-safe download batch',async()=>{
  const {model,state}=fixture(share?'ctfile':'xunlei',share)
  const a={...dir,id:'a'}, b={...dir,id:'b'}
  const paths=[]
  const seen=[]
  state.list=async (source,id)=>{
    paths.push(id)
    return !id||id==='0'?[a,b]:[{...file,grant:'live-'+id}]
  }
  state.direct=async(_,row)=>{seen.push(row.grant);return 'https://invalid.test/original'}
  state.prepare=async (_,rows)=>{seen.push(rows[0].grant);return rows}
  const groups=[a,b].map(x=>({path:[x],files:[file],parent:x.id,relative:x.name}))
  model.stack=[{...dir,id:'wrong'}]
  await model.downloadBatch([file,file],false,groups)
  assert.deepEqual(paths,[share?'':'0','a',share?'':'0','b'])
  assert.deepEqual(seen,['live-a','live-b'])
  assert.equal(state.tasks.length,2,JSON.stringify(state.effects))
  assert.equal(state.tasks[0].batch.id,state.tasks[1].batch.id)
  assert.notEqual(state.tasks[0].batch.path,state.tasks[1].batch.path)
  assert.equal(state.summaries.length,1)
  assert.equal(state.summaries[0].added,2)
  assert.ok(state.sessions.slice(share?1:0).every(s=>s.closed===1))
})

test('a changed Baidu search folder is refused before a child request, without misrouting the following group',async()=>{
  const {model,state}=fixture('baidu')
  const a={...dir,id:'/a',grant:'123'},b={...dir,id:'/b',grant:'456'}
  const row={...file,grant:'789'}
  const reads=[]
  state.list=async (_,id)=>{
    reads.push(id)
    return id==='0'?[{...a,grant:'991'},b]:[row]
  }
  const groups=[a,b].map(x=>({path:[x],files:[row],parent:x.id,relative:x.name}))
  await model.downloadBatch([row,row],false,groups)
  assert.deepEqual(reads,['0','0','/b'])
  assert.equal(state.tasks.length,1,JSON.stringify(state.effects))
  assert.equal(state.summaries[0].failed,1)
  assert.equal(state.summaries[0].added,1)
})

test('an account switch or cancellation between groups keeps only the task that was committed',async()=>{
  for(const reason of ['cancel','account']){
    const {model,state}=fixture()
    const a={...dir,id:'a'}, b={...dir,id:'b'}
    const calls=[]
    state.list=async (_,id)=>{calls.push(id);return id==='0'?[a,b]:[file]}
    state.tick=()=>{if(reason==='cancel')model.stopBatch();else state.version++}
    const groups=[a,b].map(x=>({path:[x],files:[file],parent:x.id,relative:x.name}))
    await model.downloadBatch([file,file],false,groups)
    assert.deepEqual(calls,['0','a'])
    assert.equal(state.tasks.length,1)
    assert.equal(state.summaries.length,1)
    assert.equal(state.summaries[0].added,1)
    assert.equal(state.summaries[0].stopped,true)
    assert.equal(model.scanning,false)
  }
})

test('one-time folder selection covers the entire batch and is released on failure, account switch and cancellation',async()=>{
  for(const mode of ['ok','ordinary','cancel','changed','failure','stop','login']){
    const {state,model}=fixture('pan115',true)
    const other={...file,id:'second',name:'b.txt'}
    let prepared=false
    state.pick=async valid=>{
      assert.equal(valid(),true)
      if(mode==='cancel')return undefined
      if(mode==='changed')state.version++
      if(mode==='stop')model.stopBatch()
      return 'private-choice'
    }
    state.prepare=async (session,items)=>{
      prepared=true
      if(mode==='login'){session.loginRequired=true;throw Error('请登录')}
      if(mode==='failure')throw Error('文件已变化')
      return items
    }
    let retry
    model.requestLogin=(...args)=>{retry=args.at(-1)}
    await model.downloadBatch([file,other],false,[],mode!=='ordinary')
    const sent=['ok','ordinary'].includes(mode)
    assert.equal(state.tasks.length,sent?2:0,mode)
    assert.equal(state.picks||0,mode==='ordinary'?0:1)
    assert.equal(prepared,!['cancel','changed','stop'].includes(mode),mode)
    assert.deepEqual(state.closedFolders??[],['ordinary','cancel'].includes(mode)?[]:['private-choice'])
    assert.deepEqual(state.destinations??[],mode==='ok'?['private-choice','private-choice']:[])
    assert.equal(model.scanning,false)
    if(mode==='login')assert.equal(retry?.chooseFolder,true)
  }
})

test('personal batch carries source ancestors and the chosen destination until dispatch, only unresolved entries request URLs', async () => {
  const { model, state } = fixture()
  const second = { ...file, name: 'b.bin', id: 'two' }
  const requested = [], plans = []
  model.stack = [{ ...dir, id: 'parent' }]
  state.list = async () => [file, second]
  state.pick = async () => 'choice'
  state.direct = async (_, row) => { requested.push(row.id); return 'https://invalid.test/item' }
  state.plan = (platform, owner, hint, batch, valid, destination) => {
    plans.push([platform, owner, hint.path.map(item => item.id), hint.file.id, batch.id, valid(), destination])
    return hint.file.id === file.id
  }
  assert.equal(await model.downloadBatch([dir], false, [], true), true)
  assert.deepEqual(requested, ['two'])
  assert.equal(state.summaries[0].added, 2)
  assert.deepEqual(plans, [file, second].map(row =>
    ['xunlei', 'owner', ['parent', 'dir'], row.id, state.summaries[0].id, true, 'choice']))
  assert.deepEqual(state.closedFolders, ['choice'])
  assert.deepEqual(state.destinations, ['choice'])
  assert.equal(await model.downloadBatch([file]), true)
  assert.deepEqual(requested, ['two', 'item'])
  assert.equal(plans.length, 2)
})

test('personal batch never falls through after a rejected plan or reports rolled-back drafts as accepted', async () => {
  for (const mode of ['rejected', 'session changed', 'storage full']) {
    const { model, state } = fixture()
    let requested = 0
    state.direct = async () => { requested++; return 'https://invalid.test/item' }
    state.plan = () => {
      if (mode === 'rejected') throw new Error('已在下载列表')
      if (mode === 'session changed') { state.version++; return false }
      return true
    }
    state.persist = r => {
      if (mode !== 'storage full') return true
      r.failed += r.added
      r.added = 0
      return false
    }
    assert.equal(await model.downloadBatch([dir]), false, mode)
    assert.equal(requested, 0, mode)
    if (mode === 'storage full') assert.match(state.effects.at(-1), /未能保存/)
    assert.equal(state.effects.length,mode==='session changed'?0:1)
  }
})

test('selection shows no address banner and acknowledges single and batch downloads once, only after acceptance', async () => {
  for (const selected of [[file], [file, { ...file, id:'other', name:'other.bin' }]]) {
    const {model, state} = fixture()
    const wait = gate()
    state.direct = async () => { await wait.wait; return 'https://invalid.test/item' }
    const job = model.downloadBatch(selected)
    await new Promise(done => setImmediate(done))
    assert.equal(model.scanning,true)
    assert.deepEqual(state.effects, [])
    wait.open()
    assert.equal(await job, true)
    assert.deepEqual(state.effects, ['haptic','已加入下载列表'])
    assert.equal(model.scanning,false)
    assert.equal(model.picking, false)
    assert.deepEqual(model.chosen, [])
  }
})

test('failed reservations never toast success and partial results keep a reason', async () => {
  const {model, state} = fixture()
  state.direct = async (_kind, row) => {
    if (row.id === file.id) throw new Error('文件不存在')
    return 'https://invalid.test/item'
  }
  assert.equal(await model.downloadBatch([file]), false)
  assert.deepEqual(state.effects, ['文件不存在'])
  assert.equal(await model.downloadBatch([file, {...file,id:'other',name:'other.bin'}]), true)
  assert.match(state.effects.at(-1), /1 项未加入.*文件不存在/)
  assert.equal(state.effects.length,3)
  assert.ok(!state.effects.includes('已加入下载列表'))
})

test('a verified personal selection commits before a ticket request and falls back only for unsupported originals',async()=>{
  const {model,state}=fixture()
  let ready=true
  let called=0
  state.singlePlan=(platform,owner,hint,batch,valid)=>{
    assert.equal(batch,undefined)
    assert.ok(valid())
    assert.equal(hint.file.id,file.id)
    assert.equal(platform,'xunlei')
    called++
    return ready
  }
  assert.equal(await model.downloadBatch([file]),true)
  assert.equal(called,1)
  assert.equal(state.tasks.length,0)
  assert.deepEqual(state.effects,['haptic','已加入下载列表'])
  ready=false
  assert.equal(await model.downloadBatch([file]),true)
  assert.equal(state.tasks.length,1)
  assert.equal(called,2)
})

test('empty selected folders follow the verified destination without placeholder jobs or a second toast', async()=>{
  for (const mode of ['empty','mixed','stop','denied','changed']){
    const {state,model}=fixture()
    state.list=async (_drive,id)=>id===dir.id ?
      [{...dir,id:'empty',name:'empty'},...(mode==='mixed'?[file]:[])] : []
    state.pick=()=> 'selected'
    let created=0
    state.createDirectories=async(paths,current,choice)=>{
      assert.deepEqual(paths,[['D','empty']])
      assert.equal(choice,'selected')
      assert.equal(state.closedFolders,undefined)
      assert.ok(current())
      if(mode==='stop')model.stopBatch()
      if(mode==='changed')state.version++
      if(mode==='denied'||!current())throw Error('stopped')
      created++
    }
    await model.downloadBatch([dir],false,[],true)
    assert.deepEqual(state.closedFolders,['selected'])
    assert.equal(state.tasks.length,mode==='mixed'?1:0)
    assert.equal(created,['empty','mixed'].includes(mode)?1:0)
    if(mode==='mixed')assert.deepEqual(state.effects,['haptic','已加入下载列表'])
    else if(mode==='empty')assert.deepEqual(state.effects,['haptic','已保存 1 个空文件夹'])
    else if(mode==='denied')assert.deepEqual(state.effects,['空文件夹未全部保存，请检查下载目录'])
    else assert.deepEqual(state.effects,[])
  }
})
