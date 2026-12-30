// In-memory identity, listing and cancellation checks only. No file content,
// account data, requests, temporary transfers or OS download reservations.
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { providers } from '../entry/src/main/ets/core/Providers.ts'
import { contentMd5, hasPikpakRevision } from '../entry/src/main/ets/cloud/Files.ts'
import { nativeManagement, temporaryDownload } from '../entry/src/main/ets/cloud/Capabilities.ts'
import { providerContent } from '../entry/src/main/ets/cloud/ContentLinks.ts'

const code = ['core/Links.ts', 'cloud/Original.ets', 'cloud/OriginalStamp.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
    .replace(/^import [^']*'[^']*'\s*$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('hash','util','AccountStore','DriveLogin','nativeManagement','temporaryDownload',
  'providerContent','contentMd5','hasPikpakRevision',
  stripTypeScriptTypes(code, { mode:'transform' }) + '\nreturn { originalStamp, reopenOriginal, validOriginalStamp }')
const hash = { createHash(algorithm) {
  const instance = createHash(algorithm)
  return { update: bytes => instance.update(new Uint8Array(bytes)), digest: () => instance.digest('hex') }
} }
const util = { TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text) } } }
const metadata = (id, extra = {}) => ({ id, name: 'A', bytes: 100, modified: 11, folder: false, ...extra })
const live = () => true
const quiet = /无法确认原文件/

function setup(platform = 'quark') {
  const owner = randomUUID()
  const state = { owner, generation: 0, expired: false, subject: '3', actualSubject: '3',
    events: [], rows: new Map(), size: 100 }
  const accounts = {
    active: () => ({ subject: state.subject }),
    ownerId: () => state.owner, downloadId: () => state.owner, expired: () => state.expired,
    ownerAvailable: (_, id) => state.owner === id, watching: () => {
      const revision = state.generation
      return () => revision === state.generation
    }
  }
  const drive = {
    async identify() { return state.actualSubject },
    async connect(_, workspace) { state.events.push('connect'); state.space = workspace ?? '1' },
    readWorkspace: () => state.replacedSpace ?? state.space,
    async list(parent) {
      state.events.push('list')
      if (state.insideList) await state.insideList()
      return state.rows.get(parent) ?? []
    },
    async direct(row) {
      state.events.push('direct')
      state.used = row
      if (state.insideDirect) await state.insideDirect()
      return { url: providers.find(p => p.id === platform).home, bytes: state.size, headers: {} }
    },
    async download(row, fast, valid, create) {
      assert.equal(fast, true)
      assert.equal(valid(), true)
      assert.equal(create, state.create === true)
      state.events.push(create ? 'self' : 'existing')
      return { ...await this.direct(row), fast: true }
    },
    close() { state.events.push('close') }
  }
  const open = async id => {
    assert.equal(id, platform)
    state.events.push('open')
    if (state.insideOpen) await state.insideOpen()
    return drive
  }
  const api = build(hash, util, accounts, { open, expired: err => /登录已过期/.test(err.message) }, nativeManagement, temporaryDownload, providerContent,
    contentMd5, hasPikpakRevision)
  const stamp = (row, path = [], temporary = '') => api.originalStamp(platform, owner, path, row, temporary)
  const resume = (proof, temporary = '') => api.reopenOriginal(platform, owner, proof, 100, temporary)
  return { ...api, state, stamp, resume, owner }
}

const turn = () => new Promise(resolve => setImmediate(resolve))

function pendingSiblings(platform) {
  const s = setup(platform)
  const rows = [metadata('1'), metadata('2', { name: 'B' })]
  const pending = []
  s.state.rows.set('0', rows)
  s.state.insideList = () => new Promise(resolve => pending.push(resolve))
  const read = (index, group = 'batch', register) =>
    s.reopenOriginal(platform, s.owner, s.stamp(rows[index]), 100, '', group)(live, register)
  return { ...s, read, rows, pending }
}

test('overlapping original reads share only a live listing, never a ticket, result or file verdict', async () => {
  for (const platform of ['quark', 'uc']) {
    const s = pendingSiblings(platform)
    const first = s.read(0)
    const second = assert.rejects(s.read(1), quiet)
    await turn()
    assert.equal(s.pending.length, 1)
    s.state.rows.set('0', [s.rows[0], { ...s.rows[1], modified: 22 }])
    s.pending[0]()
    await Promise.all([first, second])
    assert.equal(s.state.used.id, '1')
    const later = s.read(1)
    await turn()
    assert.equal(s.pending.length, 2)
    s.state.rows.set('0', s.rows)
    s.pending[1]()
    await later
    assert.equal(s.state.used.id, '2')
    assert.equal(s.state.events.filter(e => e === 'direct').length, 2)
  }
})

test('cancelling either coalesced reader releases its own drive and leaves the sibling list usable', async () => {
  for (const index of [0, 1]) {
    const s = pendingSiblings('quark')
    const cancel = []
    const reads = s.rows.map((_, i) => s.read(i, 'batch', stop => { cancel[i] = stop }))
    const stopped = assert.rejects(reads[index], quiet)
    await turn()
    assert.equal(s.pending.length, 1)
    cancel[index]()
    assert.equal(s.state.events.filter(e => e === 'close').length, index)
    s.pending[0]()
    await Promise.all([stopped, reads[1-index]])
    assert.equal(s.state.used, s.rows[1-index])
    assert.equal(s.state.events.filter(e => e === 'close').length, 2)
  }
})

test('other batch or policy, changed account generation and revoked permissions invalidate shared reads', async () => {
  const s = pendingSiblings('quark')
  const previous = [assert.rejects(s.read(0), quiet), assert.rejects(s.read(1), quiet),
    assert.rejects(s.read(1, 'other'), quiet)]
  await turn()
  assert.equal(s.pending.length, 2)
  s.state.generation++
  const current = assert.rejects(s.read(0), quiet)
  await turn()
  assert.equal(s.pending.length, 3)
  s.pending[0]()
  s.pending[1]()
  await Promise.all(previous)
  const sibling = assert.rejects(s.read(1), quiet)
  await turn()
  assert.equal(s.pending.length, 3)
  s.state.expired = true
  s.pending[2]()
  await Promise.all([current, sibling])
  assert.equal(s.state.events.includes('direct'), false)
  assert.equal(s.state.events.filter(e => e === 'close').length, 5)
})

test('self-contained proof has only digest segments, exact account/scope/byte binding and no live ticket fields', async () => {
  const s = setup()
  const row = metadata('1')
  for (const key of ['grant', 'download', 'thumbnail']) Object.defineProperty(row, key, { get: assert.fail })
  const proof = s.stamp(row)
  assert.match(proof, /^o1r(?:\.[a-f0-9]{64}){3}$/)
  assert.equal(proof, s.stamp(metadata('1')))
  assert.equal(s.validOriginalStamp(proof), true)
  assert.equal(s.reopenOriginal('quark', s.owner, proof, 101), undefined)
  assert.equal(s.reopenOriginal('uc', s.owner, proof, 100), undefined)
  assert.equal(s.resume(proof, randomUUID()), undefined)
  const altered = proof.slice(0, -1) + (proof.endsWith('1') ? '2' : '1')
  for (const bad of ['', null, proof + '\n', altered, proof.replace('o1r', 'o1s'), proof + '.'.repeat(5000)]) {
    assert.equal(s.validOriginalStamp(bad), false)
    assert.equal(s.resume(bad), undefined)
  }
  const again = setup()
  again.state.owner = s.owner
  const reopen = again.reopenOriginal('quark', s.owner, proof, 100)
  assert.deepEqual(again.state.events, [])
  again.state.rows.set('0', [row])
  const ticket = await reopen(live)
  assert.equal(ticket.bytes, 100)
  assert.equal(again.state.used, row)
  assert.deepEqual(again.state.events, ['open','connect','list','direct','close'])
  await reopen(live, undefined, true)
  assert.ok(again.state.events.includes('existing'))
})

test('unknown length, unsupported or malformed revision, denied and unstable identities fail closed', () => {
  const s = setup()
  for (const invalid of [{id:'0'}, {id:'@1'}, {id:'/'}, {name:'..'}, {bytes:0}, {bytes:0.1}, {folder:true},
    {exactBytes:false}, {modified:undefined}, {modified:0}, {md5:'0'}, {contentRevision:'1'},
    {downloadBlocked:true}, {space:true}, {spaceId:'2'}]) assert.equal(s.stamp(metadata('1', invalid)), '')
  assert.equal(s.stamp(metadata('1'), Array(65).fill(metadata('2', {folder:true}))), '')
  assert.equal(s.stamp(metadata('1'), [], randomUUID()), '')
  assert.equal(setup('wopan').stamp(metadata('1', {spaceId:'0', contentRevision:'1'.repeat(64)})), '')
  assert.equal(setup('baidu').stamp(metadata('/A')), '')
  assert.equal(setup('ctfile').stamp(metadata('f1')), '')
  s.state.expired = true
  assert.equal(s.stamp(metadata('1')), '')
})

test('only exact personal ancestors and one original can reopen, folder mtime may advance', async () => {
  const s = setup('uc')
  const parent = metadata('2', { folder:true, name:'P' })
  const row = metadata('1', { modified:undefined, md5:'1'.repeat(32) })
  const proof = s.stamp(row, [parent])
  const renew = s.resume(proof)
  s.state.rows.set('0', [{...parent, modified:12}])
  s.state.rows.set('2', [row])
  assert.equal((await renew(live)).bytes, 100)
  const contents = s.state.rows
  for (const changed of [{name:'B'}, {id:'2'}, {md5:'2'.repeat(32)}, {modified:12}, {bytes:101},
    {spaceId:'1'}, {downloadBlocked:true}, {readOnly:true}]) {
    contents.set('2', [{...row, ...changed}])
    await assert.rejects(renew(live), quiet)
  }
  contents.set('2', [row, {...row, downloadBlocked:true}])
  await assert.rejects(renew(live), quiet)
  contents.set('2', [row])
  contents.set('0', [{...parent, name:'B'}])
  await assert.rejects(renew(live), quiet)
  assert.equal(s.state.events.filter(x => x === 'direct').length, 1)
})

test('stored subject and fresh profile are checked; switching back never revives the old resolver', async () => {
  const s = setup()
  const row = metadata('1')
  const proof = s.stamp(row)
  const renew = s.resume(proof)
  s.state.rows.set('0', [row])
  for (const val of ['', '0', 'guest']) {
    s.state.subject = val
    assert.equal(s.stamp(row), '')
  }
  s.state.subject = '4'
  assert.equal(s.resume(proof), undefined)
  await assert.rejects(renew(live), quiet)
  assert.deepEqual(s.state.events, [])
  s.state.subject = '3'
  s.state.actualSubject = '4'
  await assert.rejects(renew(live), quiet)
  assert.deepEqual(s.state.events, ['open', 'connect', 'list', 'close'])
  s.state.actualSubject = '3'
  s.state.insideList = () => { s.state.generation++ }
  await assert.rejects(renew(live), quiet)
  s.state.insideList = undefined
  await assert.rejects(renew(live), quiet)
  assert.equal(s.state.events.includes('direct'), false)
  assert.equal((await s.resume(proof)(live)).bytes, 100)
  s.state.owner = randomUUID()
  assert.equal(s.resume(proof), undefined)
  assert.equal(s.reopenOriginal('quark', s.state.owner, proof, 100), undefined)
})

test('interruption during open/list/ticket and wrong ticket lengths never expose a result', async () => {
  const s = setup()
  const row = metadata('1')
  const renew = s.resume(s.stamp(row))
  s.state.rows.set('0', [row])
  await assert.rejects(renew(() => false), quiet)
  assert.deepEqual(s.state.events, [])
  let cancel
  for (const stage of ['insideOpen','insideList','insideDirect']) {
    s.state.events = []
    s.state[stage] = () => cancel()
    await assert.rejects(renew(live, stop => { cancel = stop }), quiet)
    delete s.state[stage]
    assert.equal(s.state.events.filter(x => x === 'close').length, 1)
    assert.equal(s.state.events.includes('direct'), stage === 'insideDirect')
  }
  s.state.size = 101
  await assert.rejects(renew(live), quiet)
  s.state.size = 100
  s.state.insideDirect = () => cancel()
  assert.equal((await renew(live)).bytes, 100)
  s.state.insideDirect = () => { s.state.expired = true }
  await assert.rejects(renew(live), quiet)
  assert.equal(s.resume(s.stamp(row)), undefined)
})

test('Baidu binds each fs_id, exact path and parent; no ambiguous or replaced entries', async () => {
  const s = setup('baidu')
  const parent = metadata('/P', { name:'P', folder:true, grant:'11' })
  const row = metadata('/P/A', { grant:'22' })
  assert.equal(s.stamp(row), '')
  assert.equal(s.stamp({...row,id:'/A'}, [parent]), '')
  assert.equal(s.stamp({...row,grant:parent.grant}, [parent]), '')
  const renew = s.resume(s.stamp(row, [parent]))
  s.state.rows.set('0', [parent]).set('/P', [row])
  assert.equal((await renew(live)).bytes, 100)
  for (const root of [[{...parent,grant:'12'}], [parent, {...parent,downloadBlocked:true}]]) {
    s.state.rows.set('0', root)
    await assert.rejects(renew(live), quiet)
  }
  s.state.rows.set('0', [parent])
  for (const rows of [[{...row,grant:'23'}], [{...row,id:'/A'}], [row, {...row,id:'/P/B',name:'B'}]]) {
    s.state.rows.set('/P', rows)
    await assert.rejects(renew(live), quiet)
  }
  assert.equal(s.state.events.filter(x => x === 'direct').length, 1)
})

test('Aliyun and CTFile recover a specific authorized space, never the current default', async () => {
  const a = setup('aliyun')
  const root = metadata('2:root', { name:'P', folder:true, space:true, spaceId:'2:root' })
  const row = metadata('2:9', { spaceId:root.id })
  // A single authorized Aliyun space can expose files directly at '0'.
  const singleton = a.resume(a.stamp(row))
  a.state.rows.set('0', [row])
  assert.equal((await singleton(live)).bytes, 100)
  a.state.rows.set('0', [{...row,id:'1:9',spaceId:'1:root'}])
  await assert.rejects(singleton(live), quiet)
  a.state.rows.set('0', [root])
  await assert.rejects(singleton(live), quiet)
  assert.equal(a.stamp({...row, spaceId:undefined}), '')
  assert.equal(a.stamp({...row, id:'1:9'}), '')
  assert.equal(a.stamp({...row,id:'1:9'}, [root]), '')
  assert.equal(a.stamp(row, [{...root,readOnly:true}]), '')
  const renew = a.resume(a.stamp(row, [root]))
  a.state.rows.set('@spaces', [root]).set(root.id, [row])
  assert.equal((await renew(live)).bytes, 100)
  a.state.rows.set('@spaces', [{...root,readOnly:true}])
  await assert.rejects(renew(live), quiet)

  const c = setup('ctfile')
  const ct = metadata('f9', { spaceId:'2' })
  const space = metadata('@ctfile:2', { space:true, spaceId:'2', folder:true })
  const proof = c.stamp(ct)
  assert.match(proof, /^o1s(?:\.[a-f0-9]{64}){4}$/)
  c.state.rows.set('@spaces', [space]).set('0', [ct])
  const reopen = c.resume(proof)
  assert.equal((await reopen(live)).bytes, 100)
  assert.equal(c.state.space, '2')
  c.state.replacedSpace = '1'
  await assert.rejects(reopen(live), quiet)
  c.state.replacedSpace = undefined
  c.state.rows.set('0', [{ ...ct, spaceId:'1' }])
  await assert.rejects(reopen(live), quiet)
  c.state.rows.set('0', [ct]).set('@spaces', [])
  await assert.rejects(reopen(live), quiet)
  assert.equal(c.state.events.filter(x => x === 'direct').length, 1)
})

test('temporary task id is bound to its directory and exactly one verified object; no replay', async () => {
  const s = setup('quark')
  const id = randomUUID()
  const base = metadata('3', { folder:true, name:'文析助手临时转存' })
  const dir = metadata('2', { folder:true, name:'tr_1_' + id.slice(0,8) })
  const row = metadata('1')
  const path = [base, dir]
  assert.equal(s.stamp(row, path), '')
  assert.equal(s.stamp(row, [dir], id), '')
  const proof = s.stamp(row, path, id)
  const alias = id.slice(0,8) + randomUUID().slice(8)
  assert.equal(s.resume(proof, alias), undefined)
  assert.equal(s.resume(proof), undefined)
  const renew = s.resume(proof, id)
  s.state.rows.set('0', [base]).set('3', [dir]).set('2', [row])
  assert.equal((await renew(live)).bytes, 100)
  s.state.rows.set('2', [row, metadata('4')])
  await assert.rejects(renew(live), quiet)
  s.state.rows.set('2', [row]).set('3', [{...dir, id:'4'}])
  await assert.rejects(renew(live), quiet)
  assert.equal(s.state.events.filter(x => x === 'direct').length, 1)
})

test('local-only identity requires a fixed row, personal space and a durable version', async () => {
  const mobile = setup('c139')
  mobile.state.subject = mobile.state.actualSubject = ''
  const row = metadata('1', { spaceId:'0' })
  const proof = mobile.stamp(row)
  mobile.state.rows.set('0', [row])
  assert.equal((await mobile.resume(proof)(live)).bytes, 100)
  assert.equal(mobile.stamp({...row,spaceId:'@c139:11',readOnly:true}), '')
  const p = setup('pikpak')
  const item = metadata('1', { modified:undefined, contentRevision:'gcid:' + 'a'.repeat(40) })
  const resume = p.resume(p.stamp(item))
  p.state.rows.set('0', [item])
  assert.equal((await resume(live)).bytes, 100)
  p.state.rows.set('0', [{ ...item, contentRevision:'gcid:' + 'b'.repeat(40) }])
  await assert.rejects(resume(live), quiet)
})

test('the deepest valid path fits the queue; repeated ancestors and invalid exact lengths are excluded', () => {
  const s = setup('pan123')
  const row = metadata('1')
  const path = Array.from({length:64}, (_, i) => metadata(String(i + 2), {folder:true}))
  const proof = s.stamp(row, path)
  assert.equal(proof.length, 4358)
  assert.equal(s.validOriginalStamp(proof), true)
  assert.equal(s.stamp(row, [path[0],path[0]]), '')
  assert.equal(s.stamp({...row,exactBytes:0}), '')
  assert.equal(s.stamp({...row,modified:undefined,md5:'0'.repeat(32)}), '')
  assert.equal(s.stamp({...row,md5:'1'.repeat(32),contentRevision:'2'.repeat(32)}), '')
  assert.equal(setup('baidu').stamp({...row, id:'/A',grant:123}), '')
})

test('a single live self-transfer intent cannot extend to a different request, folder or changed file', async () => {
  for (const mode of ['first', 'stale', 'refresh', 'batch', 'ordinary','changed']) {
    const s = setup()
    const selected = metadata('1')
    s.state.rows.set('0', [mode === 'changed' ? metadata('1',{modified:20}) : selected])
    s.state.create = mode === 'first'
    const open = s.reopenOriginal('quark',s.owner,s.stamp(selected),100,'',mode === 'batch' ? 'other' : '',
      mode === 'refresh' ? undefined : () => mode !== 'stale')
    if (mode === 'changed') {
      await assert.rejects(open(live,undefined,true))
      assert.ok(!s.state.used)
    } else {
      await open(live,undefined,mode !== 'ordinary')
      assert.equal(s.state.events.includes('self'), s.state.create, mode)
    }
  }
})

test('an explicit expired login is distinguished from changed content only for a current owner',async()=>{
  for(const mode of ['current','changed','network']){
    const s=setup()
    const row=metadata('1')
    s.state.rows.set('0',[row])
    s.state.insideDirect=()=>{
      if(mode==='changed') s.state.generation++
      throw new Error((mode==='network'?'网络中断':'登录已过期')+' https://invalid.test/private')
    }
    await assert.rejects(s.resume(s.stamp(row))(live),err=>
      !/private/.test(err.message) && (mode==='current' ? err.message==='登录已过期' : quiet.test(err.message)))
  }
})
