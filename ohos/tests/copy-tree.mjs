// Source metadata, account, transport and Wi-Fi are in-memory fixtures only.
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import assert from 'node:assert/strict'

const code = path => readFileSync(new URL('../entry/src/main/ets/cloud/' + path, import.meta.url), 'utf8')
const names = code('uploads/UploadFile.ets').split('export function validName')[1].split('// MD5')[0]
const source = ['function validName' + names, ...['Files.ts', 'Capabilities.ts', 'ContentLinks.ts',
  'drives/FamilySpaces.ts', 'copy/CopyPolicy.ets', 'copy/CopySource.ets', 'copy/DriveCopy.ets', 'copy/CopyTree.ets'].map(code)]
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const build = new Function('AccountStore', 'DriveLogin', 'WifiAccess',
  stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn {CopyTree,DriveCopy,FamilySpaces}')
const noop = () => {}
const flush = () => new Promise(resolve => setImmediate(resolve))
const folder = (id, name = id) => ({ name, id, folder: true, bytes: 0, download: '' })
const file = (id, name = id, bytes = 5) => ({ name, id, folder: false, bytes, download: '', modified: 7 })

function fixture(platform = 'quark', selected = folder('selected'), parent = '0', wifi = true, target, family) {
  const rows = new Map([[parent, [selected]], [selected.id, []]])
  const state = {
    book: {}, owner: 'one', current: true, opens: 0, closes: 0, pins: 0, releases: 0,
    wifi: true, list: [], requests: 0
  }
  const account = {
    verifyCopy: (binding, id, source) => binding===target && id==='first' && source===true,
    ownerId: () => state.owner,
    active: () => ({subject:'first'}),
    canRelogin: () => state.verified !== false,
    watching() { const initial = state.book; return () => initial === state.book }
  }
  const login = {
    expired: e => e.message.includes('登录已过期'),
    async open() {
      state.opens++
      if (state.start) await state.start()
      return {
        async connect() { if (state.failure) throw new Error(state.failure) },
        async identify() { state.identifies=(state.identifies??0)+1;return state.identity },
        async list(id) {
          state.list.push(id)
          if (state.enter) await state.enter(id)
          if (state.deniedEmpty === id) {
            const spaces = new FamilySpaces(platform)
            const home = spaces.publish(spaces.begin(), [{id:'11',name:'家庭云'}])[1]
            return spaces.children([], spaces.locate(home.id, true), '', true)
          }
          return rows.get(id)?.map(item => ({ ...item })) ?? []
        },
        async direct() { state.requests++; throw new Error('must not read content') },
        close() { state.closes++ }
      }
    }
  }
  const access = {
    valid: () => state.wifi,
    async acquire() { if (state.pin) await state.pin(); if (state.wifi) state.pins++; return state.wifi },
    async release() { state.releases++ }
  }
  const { CopyTree, DriveCopy, FamilySpaces } = build(account, login, access)
  const tree = new CopyTree({ cacheDir: '/synthetic' }, platform, parent, selected, wifi, () => state.current, target, undefined, family)
  return { rows, state, tree, DriveCopy }
}

test('folder discovery is breadth first, keeps empty directories and returns real, dormant DriveCopy leaves', async () => {
  const { tree, rows, state, DriveCopy } = fixture()
  rows.set('selected', [folder('a'), folder('empty'), file('f', 'movie.mp4')])
  rows.set('a', [folder('deep'), file('g', 'notes.txt', 13)])
  rows.set('deep', [file('h', 'other.txt', 17)])
  const plan = await tree.scan(noop)
  assert.deepEqual(state.list, ['0', 'selected', 'a', 'empty', 'deep'])
  assert.equal(tree.folder, true)
  assert.equal(tree.bytes, 0)
  assert.deepEqual(plan.directories.map(d => [d.name, d.parent?.name]), [
    ['selected', undefined], ['a', 'selected'], ['empty', 'selected'], ['deep', 'a']
  ])
  assert.deepEqual(plan.files.map(n => [n.name, n.parent.name]), [
    ['movie.mp4', 'selected'], ['notes.txt', 'a'], ['other.txt', 'deep']
  ])
  assert.equal(plan.total, 35)
  assert.ok(plan.files.every(n => n.source instanceof DriveCopy && n.source.valid()))
  assert.ok([...plan.files, ...plan.directories].every(n => !n.identity && !n.remote))
  assert.equal(state.requests, 0)
  await assert.rejects(tree.prepare(noop, noop), /copy-reply/)
  plan.directories[1].identity = 'destination-a'
  plan.directories[1].remote = 'new-a'
  plan.files[0].identity = 'already-transferred'
  await Promise.all([tree.dispose(), tree.dispose()])
  assert.equal(state.closes, 1)
  assert.equal(state.releases, 1)
  rows.get('selected').reverse()
  const resumed = await tree.scan(noop)
  assert.equal(resumed, plan)
  assert.equal(resumed.files[0].identity, 'already-transferred')
  assert.equal(resumed.directories[1].remote, 'new-a')
  assert.equal(resumed.directories[1].identity, 'destination-a')
  await tree.dispose()
  assert.equal(state.releases, state.pins)
})

test('a retry rejects changed membership or replaced objects without replacing the original plan', async () => {
  const { tree, rows } = fixture()
  rows.set('selected', [folder('dir')])
  const original = file('a')
  rows.set('dir', [original])
  const plan = await tree.scan(noop)
  plan.files[0].identity = 'confirmed'
  await tree.dispose()
  for (const modified of [[], [original, file('new')], [{ ...original, bytes: 7 }],
    [{ ...original, modified: 9 }], [{ ...original, name: 'rename' }], [file('replacement', 'a')]]) {
    rows.set('dir', modified)
    await assert.rejects(tree.scan(noop), /copy-changed/)
    await tree.dispose()
  }
  rows.set('dir', [original])
  assert.equal(await tree.scan(noop), plan)
  assert.equal(plan.files[0].identity, 'confirmed')
  await tree.dispose()
})

test('directory and leaf verification rewalk the source ancestors, never destination IDs', async () => {
  const { tree, rows, state } = fixture()
  rows.set('selected', [folder('a')])
  rows.set('a', [folder('b')])
  rows.set('b', [file('f')])
  const plan = await tree.scan(noop)
  plan.directories[1].remote = 'target-other'
  state.list = []
  await plan.files[0].verify(noop)
  assert.deepEqual(state.list.slice(0, 3), ['0', 'selected', 'a'])
  rows.set('selected', [folder('elsewhere', 'a')])
  await assert.rejects(plan.files[0].verify(noop), /copy-changed/)
  await tree.dispose()
  rows.set('selected', [folder('a')])
  await tree.scan(noop)
  rows.set('0', [])
  await assert.rejects(plan.directories[2].verify(noop), /copy-changed/)
  await tree.dispose()
})

test('reject invalid or unreadable rows, ambiguous names, duplicate IDs, cycles, depth and count overflow', async () => {
  for (const [children, error] of [
    [[file('x', '..')], /name/], [[file('x', 'hidden', 0)], /empty/],
    [[{ ...file('x'), exactBytes: false }], /copy-reply/],
    [[{ ...file('x'), downloadBlocked: true }], /copy-reply/],
    [[{ ...folder('private'), readOnly: true }], /copy-reply/],
    [[file('x', 'playlist.m3u8')], /copy-reply/],
    [[folder('a', 'Same'), file('f', 'same')], /duplicate/],
    [[file('a', 'e\u0301'), file('b', 'É')], /duplicate/],
    [[file('shared', 'a'), file('shared', 'b')], /copy-changed|duplicate/],
    [[folder('selected', 'again')], /tree|copy-changed/],
    [[file('a', 'big', Number.MAX_SAFE_INTEGER), file('b')], /tree/],
    [Array.from({ length: 3001 }, (_, i) => file('f' + i)), /tree/],
    [Array.from({ length: 10000 }, (_, i) => folder('d' + i)), /tree/]
  ]) {
    const { tree, rows, state } = fixture()
    rows.set('selected', children)
    await assert.rejects(tree.scan(noop), error)
    await tree.dispose()
    assert.equal(state.requests, 0)
    assert.equal(state.releases, state.pins)
  }
  const { tree, rows } = fixture()
  for (let i = 0; i < 40; i++) rows.set(i ? 'd' + i : 'selected', [folder('d' + (i + 1))])
  await assert.rejects(tree.scan(noop), /tree/)
  await tree.dispose()
})

test('Baidu verifies complete path and exact fs_id on folders and files, including IDs larger than JS safe integers', async () => {
  const root = { ...folder('/root', 'root'), grant: '9007199254740992001' }
  const { tree, rows } = fixture('baidu', root)
  rows.set('/root', [{ ...file('/root/a', 'a'), grant: '9007199254740992002' }])
  const plan = await tree.scan(noop)
  rows.set('0', [{ ...root, grant: '9007199254740992000' }])
  await assert.rejects(plan.files[0].verify(noop), /copy-changed/)
  await tree.dispose()
  rows.set('0', [root])
  rows.get('/root')[0].grant = '9007199254740992003'
  await assert.rejects(tree.scan(noop), /copy-changed/)
  for (const entry of [
    { ...file('/another/a', 'a'), grant: '2' },
    file('/root/a', 'a'),
    { ...folder('/root/alias', 'alias'), grant: root.grant }
  ]) {
    const bad = fixture('baidu', root)
    bad.rows.set('/root', [entry])
    await assert.rejects(bad.tree.scan(noop), /copy-reply|tree|copy-changed/)
    await bad.tree.dispose()
  }
})

test('a missing 115 pick code, wrong drive space or revoked Wopan content revision stops the tree', async () => {
  const pan = fixture('pan115', folder('12'))
  pan.rows.set('12', [file('13')])
  await assert.rejects(pan.tree.scan(noop), /copy-reply/)
  pan.rows.get('12')[0].grant = 'synthetic'
  const allowed = await pan.tree.scan(noop)
  assert.equal(allowed.files.length, 1)
  await pan.tree.dispose()
  const ali = fixture('aliyun', { ...folder('d:folder', 'folder'), spaceId: 'd:root' })
  ali.rows.set('d:folder', [{ ...file('b:file', 'file'), spaceId: 'b:root' }])
  await assert.rejects(ali.tree.scan(noop), /copy-reply/)
  const wo = fixture('wopan')
  wo.rows.set('selected', [file('1')])
  await assert.rejects(wo.tree.scan(noop), /copy-reply/)
  const entry = wo.rows.get('selected')[0]
  entry.contentRevision = 'original'
  const plan = await wo.tree.scan(noop)
  await wo.tree.dispose()
  entry.grant = 'rotated'
  assert.equal(await wo.tree.scan(noop), plan)
  await wo.tree.dispose()
  entry.contentRevision = 'replaced'
  await assert.rejects(wo.tree.scan(noop), /copy-changed/)
})

test('owner, account generation, validity and Wi-Fi must survive the whole attempt', async () => {
  for (const mode of ['book', 'owner', 'current', 'wifi', 'denied', 'login', 'network', 'guard']) {
    const { tree, state } = fixture()
    if (mode === 'denied') state.wifi = false
    if (mode === 'login') state.failure = '登录已过期'
    if (mode === 'network') state.failure = 'https://synthetic.invalid/private'
    state.enter = () => {
      if (mode === 'book') state.book = {}
      if (mode === 'owner') state.owner = 'two'
      if (mode === 'current') state.current = false
      if (mode === 'wifi') state.wifi = false
    }
    let interrupted = false
    const guard = () => {
      if (mode === 'guard' && state.list.length && !interrupted) {
        interrupted = true
        throw new Error('background')
      }
    }
    await assert.rejects(tree.scan(guard), mode === 'guard' ? /background/ : mode === 'network' ? /copy-network/ :
      ['wifi', 'denied'].includes(mode) ? /copy-wifi/ : /account/)
    await tree.dispose()
    assert.equal(state.opens, state.closes, mode)
    assert.equal(state.pins, state.releases, mode)
    if (mode === 'denied') assert.equal(state.opens, 0)
  }
  const { tree, state, rows } = fixture('quark', folder('root'), '0', false)
  state.wifi = false
  rows.set('root', [file('one')])
  const plan = await tree.scan(noop)
  await tree.dispose()
  state.book = {}
  assert.equal(plan.files[0].source.valid(), false)
  await assert.rejects(tree.scan(noop), /account/)
  assert.equal(state.opens, 1)
  assert.equal(state.pins, 0)
})

test('cancel unwinds a hung operation and isolates late login results from the next attempt', async () => {
  for (const phase of ['pin', 'start', 'enter']) {
    const { tree, state } = fixture()
    let resume
    state[phase] = () => new Promise(resolve => { resume = resolve })
    const pending = tree.scan(noop)
    await flush()
    assert.ok(resume)
    await assert.rejects(tree.scan(noop), /stopped/)
    tree.cancel()
    tree.cancel()
    if (phase === 'pin') resume()
    await assert.rejects(pending, /stopped/)
    await tree.dispose()
    state[phase] = undefined
    const plan = await tree.scan(noop)
    if (phase !== 'pin') resume()
    await flush()
    await plan.directories[0].verify(noop)
    assert.equal(plan.total, 0)
    assert.equal(plan.files.length, 0)
    assert.equal(state.opens - state.closes, 1)
    state.wifi = false
    assert.throws(() => tree.checkNetwork(), /copy-wifi/)
    await tree.dispose()
    assert.equal(state.releases, state.pins)
    assert.equal(state.closes, state.opens)
  }
})

test('same-provider trees check the current account before planning even an empty folder', async()=>{
  const target={platform:'quark',ownerId:'two',valid:()=>true}
  const {tree,state}=fixture('quark',folder('root'),'0',true,target)
  state.identity='second'
  await assert.rejects(tree.scan(noop),/account/)
  assert.deepEqual(state.list,['0'])
  state.identity='first'
  const plan=await tree.scan(noop)
  assert.equal(plan.directories.length,1)
  await tree.dispose()
})

function householdTree(platform='tianyi', destination='uc') {
  const scope = '@'+platform+':11'
  const home = {...folder(scope,'家庭云'), space:true, spaceId:scope, readOnly:true}
  const dir = n => ({...folder(scope+':d:'+n,'dir'+n), spaceId:scope, readOnly:true})
  const path = [home,dir(1)]
  const selected = dir(2)
  const sub = dir(3)
  const empty = dir(4)
  const leaf = {...file(scope+':f:5','notice.txt'),readOnly:true,spaceId:scope}
  if (platform==='wopan') Object.assign(leaf,{grant:'ephemeral',contentRevision:'e'.repeat(64)})
  const target = {ownerId:'B',platform:destination,valid:()=>true}
  const f = fixture(platform,selected,path[1].id,true,target,path)
  f.state.identity='first'
  f.rows.set('@spaces',[home])
  f.rows.set(home.id,[path[1]])
  f.rows.set(selected.id,[empty,sub])
  f.rows.set(sub.id,[leaf])
  return {...f,home,path,selected,sub,empty,leaf}
}

test('family folders re-open the household before empty-directory and leaf writes on all three providers', async () => {
  for (const platform of ['c139','tianyi','wopan']) {
    const {tree,state,home,path,selected,sub,empty,rows} = householdTree(platform)
    const plan = await tree.scan(noop)
    assert.equal(tree.manualResume,true)
    assert.equal(tree.origin(),undefined)
    assert.equal(plan.total,5)
    assert.deepEqual(plan.directories.map(row=>row.name),['dir2','dir4','dir3'])
    assert.deepEqual(state.list,['@spaces',home.id,path[1].id,selected.id,empty.id,sub.id])
    const leaf = plan.files[0]
    assert.equal(leaf.source.manualResume,true)
    assert.equal(leaf.source.origin(),undefined)
    assert.doesNotMatch(JSON.stringify(leaf.source),/ephemeral/)
    state.list=[]
    await leaf.verify(noop)
    assert.deepEqual(state.list,['@spaces',home.id,path[1].id,selected.id])
    state.list=[]
    await plan.directories[1].verify(noop)
    assert.deepEqual(state.list,['@spaces',home.id,path[1].id,selected.id,empty.id])
    assert.equal(state.identifies??0,platform==='c139'?0:3)
    rows.set('@spaces',[])
    await assert.rejects(plan.directories[1].verify(noop),/copy-changed/)
    assert.equal(state.requests,0)
    await tree.dispose()
    assert.equal(state.pins,state.releases)
  }
})

test('family scans fail closed on ambiguous paths, weak revisions, cycles, revoked access and substituted owners', async () => {
  assert.throws(()=>householdTree('tianyi','tianyi'),/copy-denied/)
  for (const mode of ['space','parent','cycle','copy','weak','account','identity','blocked','grant','changed']) {
    const {tree,rows,path,home,sub,leaf,state,selected} = householdTree(mode==='grant'||mode==='changed'?'wopan':'tianyi')
    if(mode==='space') rows.set('@spaces',[home,{...home}])
    if(mode==='parent') rows.set(home.id,[{...path[1],name:'renamed'}])
    if(mode==='cycle') rows.set(sub.id,[selected])
    if(mode==='copy') rows.set(selected.id,[sub,leaf])
    if(mode==='weak') leaf.modified=undefined
    if(mode==='account') state.verified=false
    if(mode==='identity') state.identity='other'
    if(mode==='blocked') leaf.downloadBlocked=true
    if(mode==='grant') leaf.grant=undefined
    if(mode==='changed') {
      await tree.scan(noop)
      await tree.dispose()
      leaf.contentRevision='d'.repeat(64)
    }
    await assert.rejects(tree.scan(noop), /copy-denied|copy-changed|tree|account/,mode)
    assert.equal(state.requests,0)
    assert.equal(state.pins,state.releases)
  }
})

test('a family empty-page refusal remains browsable but cannot create a destination on scan, verification or retry', async () => {
  const {tree,state,empty} = householdTree()
  state.deniedEmpty = empty.id
  await assert.rejects(tree.scan(noop), /copy-denied/)
  state.deniedEmpty = ''
  const plan = await tree.scan(noop)
  const dir = plan.directories.find(node=>node.name === empty.name)
  await dir.verify(noop)
  state.deniedEmpty = empty.id
  await assert.rejects(dir.verify(noop), /copy-denied/)
  await tree.dispose()
  await assert.rejects(tree.scan(noop), /copy-denied/)
  assert.equal(state.requests, 0)
  assert.equal(state.pins, state.releases)
})
