// Only read source modules, never a picker grant or personal file. The
// SQLite journal and all transfer boundaries stay inside this Node process.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID, createHash } from 'node:crypto'
import { readFileSync, statSync } from 'node:fs'
import { DatabaseSync } from 'node:sqlite'
import { loadDrive } from './support/drive.mjs'

const modules = ['UploadFile.ets','UploadLocation.ts','UploadSelection.ets','UploadTask.ets',
  'LocalRecovery.ets','UploadQueue.ets'].map(path => 'uploads/' + path)
const sources = ['LocalRecovery.ets','UploadFile.ets'].map(name => {
  const url = new URL('../entry/src/main/ets/cloud/uploads/' + name, import.meta.url)
  const {ino, mtimeNs, ctimeNs} = statSync(url, {bigint: true})
  const bytes = readFileSync(url)
  return {name, bytes, stat: {ino, mtimeNs, ctimeNs, mtime: Number(mtimeNs) / 1e9,
    size: bytes.length, location: 1, isDirectory: () => false, isFile: () => true, isSymbolicLink: () => false}}
})
const tick = () => new Promise(resolve => setImmediate(resolve))
const noop = () => {}

function setup(t) {
  const sqlite = new DatabaseSync(':memory:')
  t.after(() => sqlite.close())
  const owner = randomUUID(), subject = randomUUID(), access = randomUUID()
  const s = {owner, subject, access, remote: subject, current: 0, platform: 'uc', requests: 0,
    submissions: 0, failure: 'network', picks: 0, selected: [0], opened: new Set(), read: 0}
  const db = {
    async executeSql(sql) {sqlite.exec(sql)},
    executeSync(sql, args = []) {
      if (s.rejectErase && sql.startsWith('DELETE FROM local_uploads WHERE id')) throw new Error('disk')
      if (s.rejectCommit && sql.includes('INSERT') && JSON.parse(args[1]).pending) throw new Error()
      sqlite.prepare(sql).run(...args)
    },
    async querySql(sql) {
      const rows = sqlite.prepare(sql).all()
      let i = -1
      return {close: noop, goToNextRow: () => ++i < rows.length, getString: k => Object.values(rows[i])[k]}
    }
  }
  const records = () => sqlite.prepare('SELECT state FROM local_uploads').all().map(r => JSON.parse(r.state))
  const context = {getApplicationContext: () => ({on(_, cb) {s.lifecycle = cb}, off: noop})}
  const env = {
    deviceInfo: {sdkApiVersion: 26}, UploadRow: null, mimeOf: () => '', extension: () => '', uploadError: value => value,
    picker: {DocumentSelectOptions: class {}, DocumentViewPicker: class {async select(options) {
      s.picks++
      s.limit = options.maxSelectNumber
      if (s.wait) await s.wait
      return s.selected
    }}},
    pickedUri: index => !!sources[index], fileUri: {FileUri: class {isRemoteUri() {return false}}},
    fs: {OpenMode: {}, async open(index) {
      const fd = {index}
      s.opened.add(fd)
      return {fd, name: sources[index].name}
    }, async close(file) {assert.ok(s.opened.delete(file.fd))},
    async stat(fd) {return {...sources[fd.index].stat, ...s.stat}},
    async read(fd, buffer, {offset, length}) {
      new Uint8Array(buffer).set(sources[fd.index].bytes.subarray(offset, offset + length))
      if (s.corrupt) new Uint8Array(buffer)[0] ^= 1
      s.read += length
      return length
    }},
    hash: {createHash(name) {
      const digest = createHash(name)
      return {update: bytes => digest.update(new Uint8Array(bytes)), digest: () => digest.digest('hex')}
    }},
    AccountStore: {ownerId: () => s.owner, active: () => ({subject: s.subject}), canRelogin: () => !s.unverified,
      watching() { const gen = s.current; return () => s.current === gen }},
    DriveLogin: {open: async () => ({
      connect: async (_, workspace) => { s.workspace = workspace }, uploadSpace: () => s.space ?? s.workspace,
      list: async parent => { s.onList?.(); return s.list?.(parent) ?? [] },
      identify: async () => s.remote, close: noop,
      verifyDestination: async (_, id) => { s.verified = id }
    })},
    uploadAccess: async () => s.access, uploadParent: async (_, parent) => parent,
    setInterval: noop, clearInterval: noop, setTimeout,
    UploadSession: class {
      constructor(platform, parent) {this.platform = platform; this.parent = parent}
      get submitted() { return !!this.sent }
      set submitted(value) {
        if (value && !this.sent) this.beforeSubmit?.()
        if (!value && this.sent && !this.reservation) this.afterDecline?.()
        this.sent = value
      }
      checkAccount() {}
      close() {}
    },
    async sendFile(session, file) {
      s.requests++
      if (!s.missingHash && ['uc', 'baidu', 'pan123'].includes(session.platform)) await file.hashes(false)
      if (s.failure === 'network') throw new Error('network')
      session.submitted = true
      s.submissions++
      s.onSubmit?.()
      if (s.failure === 'decline') session.submitted = false
      if (s.failure) throw new Error('network')
      return file.name
    }
  }
  const boot = async () => {
    let local
    const {UploadQueue:q, LocalRecovery} = loadDrive(modules, ['UploadQueue','LocalRecovery'], {
      ...env, CopyRecovery: {async open(_, blocked) {
        local = await LocalRecovery.open(db, blocked)
        return {local, busy: () => false, hasTarget: () => false, shows: () => true, rows: () => [],
          pause: noop, forget() {local.forget()}}
      }}
    })
    await q.restore(context)
    return q
  }
  const idle = async q => {
    for (let i = 0; i < 100 && (q.picking || q.active.size); i++) await tick()
    assert.equal(q.picking, false)
    assert.equal(q.active.size, 0)
    assert.equal(s.opened.size, 0)
  }
  const choose = async (parent = '0', workspace = '', path = []) => {
    const q = await boot()
    await q.pick(context, s.platform, parent, false, workspace, path)
    await idle(q)
    return q
  }
  return {s, boot, choose, idle, records}
}

test('each interrupted picker item requires a separate user action and a single provider hash pass', async t => {
  const {s, boot, choose, idle, records} = setup(t)
  s.selected = [0,1]
  await choose()
  const saved = records()
  assert.equal(saved.length, 2)
  assert.equal(s.read, sources[0].bytes.length + sources[1].bytes.length)
  const serialized = JSON.stringify(saved)
  for (const value of [s.subject, s.access, 'file://', ...sources.map(x => createHash('sha256').update(x.bytes).digest('hex'))]) {
    assert.ok(!serialized.includes(value))
  }
  const q = await boot()
  const rows = q.rows()
  assert.ok(rows.length === 2 && rows.every(r => r.reselect && r.retryable && !r.active && !r.copying))
  await q.resumeAll(rows.map(r => r.id), () => true)
  assert.equal(s.picks, 1)
  s.selected = [0]
  s.failure = ''
  const id = rows.find(r => r.name === sources[0].name).id
  q.start(id)
  q.start(id)
  await idle(q)
  assert.equal(s.limit, 1)
  assert.equal(s.picks, 2)
  assert.equal(s.submissions, 1)
  assert.equal(s.read, 2 * sources[0].bytes.length + sources[1].bytes.length)
  assert.ok(q.rows().find(r => r.id === id).finished)
  assert.ok(q.location(id))
  assert.equal(records().length, 1)
  const next = await boot()
  assert.equal(next.rows().length, 1)
  assert.equal(next.rows()[0].name, sources[1].name)
})

test('cancellation, wrong selection, swapped inode, same-size mutation and changed account fail before submit', async t => {
  const {s, boot, choose, idle, records} = setup(t)
  await choose()
  s.failure = ''
  const id = records()[0].id
  for (const change of [{selected: []},{selected:[1]},{stat:{ino:0n}}, {corrupt:true},
    {remote:randomUUID()}, {subject:randomUUID()}, {owner:randomUUID()}, {unverified:true}]) {
    const old = {...s}
    Object.assign(s, change)
    const q = await boot()
    q.start(id)
    await idle(q)
    assert.equal(s.submissions, 0)
    assert.equal(records()[0].id, id)
    if (change.owner) assert.equal(q.rows().length, 0)
    for (const key of Object.keys(change)) s[key] = old[key]
  }
})

test('a lost receipt locks the target across restart; a known decline does not', async t => {
  for (const failure of ['receipt', 'decline']) {
    const {s, boot, choose, idle, records} = setup(t)
    s.failure = failure
    await choose()
    const q = await boot()
    const item = q.rows()[0]
    assert.equal(item.uncertain, failure === 'receipt')
    assert.equal(records()[0].pending, item.uncertain)
    s.failure = ''
    q.start(item.id)
    await idle(q)
    if (item.uncertain) {
      assert.equal(s.picks, 1)
      assert.equal(s.submissions, 1)
      assert.ok(q.unconfirmed.has(records()[0].target))
    } else {
      assert.equal(s.submissions, 2)
      assert.equal(records().length, 0)
    }
  }
})

test('a missing preflight digest or failed pending journal cannot dispatch a write', async t => {
  for (const key of ['missingHash','rejectCommit']) {
    const {s, choose, records} = setup(t)
    s[key] = true
    s.failure = ''
    await choose()
    assert.equal(s.submissions, 0)
    assert.ok(records().every(r => !r.pending))
  }
})

test('only an acknowledged, committed removal frees that exact local target without replaying it', async t => {
  const {s, choose, boot, idle, records} = setup(t)
  s.failure = 'receipt'
  const initial = await choose()
  const entry = records()[0]
  for (const q of [initial, await boot()]) {
    const item = q.rows()[0]
    assert.equal(item.acknowledge, true)
    assert.ok(q.unconfirmed.has(entry.target))
  }
  const q = await boot()
  const context = {getApplicationContext: () => ({on:noop, off:noop})}
  const pick = () => q.pick(context, s.platform, '0', false, '', [])
  q.remove(entry.id)
  assert.equal(q.rows().length, 1)
  s.rejectErase = true
  q.remove(entry.id, true)
  await assert.rejects(pick(), /pending/)
  assert.equal(q.rows().length, 1)
  assert.equal(records().length, 1)
  s.rejectErase = false
  q.remove(entry.id, true)
  assert.equal(q.rows().length, 0)
  assert.equal(records().length, 0)
  assert.equal(q.unconfirmed.has(entry.target), false)
  assert.equal(s.submissions, 1)
  s.failure = ''
  await pick()
  await idle(q)
  assert.equal(s.submissions, 2)
  assert.ok(q.rows()[0].finished)
})

test('removing an in-flight upload cannot acknowledge a receipt that was not yet shown', async t => {
  const {s, boot, idle, records} = setup(t)
  const q = await boot()
  s.onSubmit = () => q.remove(q.rows()[0].id)
  s.failure = 'receipt'
  await q.pick({getApplicationContext: () => ({on:noop, off:noop})}, s.platform, '0', false, '', [])
  await idle(q)
  const entry = records()[0]
  assert.ok(entry?.pending)
  assert.ok(q.unconfirmed.has(entry.target))
  assert.equal(q.rows()[0].acknowledge, true)
  q.remove(entry.id, true)
  assert.equal(q.unconfirmed.has(entry.target), false)
  assert.equal(records().length, 0)
  assert.equal(s.submissions, 1)
})

test('manual selection cannot resurrect a removed, cancelled, expired or cleared upload', async t => {
  for (const stop of ['remove','pause','switch','forget']) {
    const {s, choose, boot, idle, records} = setup(t)
    await choose()
    const q = await boot()
    const id = q.rows()[0].id
    let done
    s.wait = new Promise(resolve => done = resolve)
    s.failure = ''
    q.start(id)
    if (stop === 'switch') { s.current++; q.refreshCopies() }
    else if (stop === 'forget') q.forgetCopies()
    else q[stop](id)
    done()
    await idle(q)
    assert.equal(s.submissions, 0)
    assert.equal(records().length, ['remove','forget'].includes(stop) ? 0 : 1)
  }
})

test('Baidu ancestor names and addresses are not stored; the immutable directory ID must still match', async t => {
  const {s, choose, boot, idle, records} = setup(t)
  s.platform = 'baidu'
  const name = randomUUID()
  const directory = {id:'/' + name, folder:true, name, grant:'45'}
  await choose(directory.id, directory.grant, [directory])
  assert.ok(!JSON.stringify(records()).includes(name))
  s.list = parent => parent === '0' ? [directory] : []
  s.failure = ''
  const q = await boot()
  const id = q.rows()[0].id
  directory.grant = '46'
  q.start(id)
  await idle(q)
  assert.equal(s.submissions, 0)
  directory.grant = '45'
  q.start(id)
  await idle(q)
  assert.equal(s.verified, '45')
  assert.equal(s.submissions, 1)
  assert.equal(q.location(id).path[0].id, directory.id)
})

test('a changed space, account or background during destination lookup invalidates the whole action', async t => {
  for (const stop of ['space','background','owner']) {
    const {s, choose, boot, idle, records} = setup(t)
    s.platform = 'ctfile'
    await choose('0', '42')
    const q = await boot()
    s.failure = ''
    if (stop === 'space') s.space = '43'
    else s.onList = () => {
      if (stop === 'owner') s.current++
      else s.lifecycle.onApplicationBackground()
    }
    q.start(q.rows()[0].id)
    await idle(q)
    assert.equal(s.workspace, '42')
    assert.equal(s.submissions, 0)
    assert.equal(records().length, 1)
  }
})

test('a stalled directory lookup releases its picker slot on pause and cannot overwrite a newer retry', async t => {
  const {s, choose, boot, idle, records} = setup(t)
  await choose()
  const q = await boot()
  s.failure = ''
  const id = q.rows()[0].id
  let release
  s.list = () => new Promise(resolve => release = resolve)
  q.start(id)
  await tick()
  assert.ok(release)
  q.pause(id)
  await idle(q)
  s.list = undefined
  q.start(id)
  await idle(q)
  release([])
  await tick()
  assert.equal(s.submissions, 1)
  assert.equal(records().length, 0)
  q.forgetCopies()
  assert.equal(q.rows().length, 0)
})

test('a reselected Aliyun upload requires the originally resolved storage space', async t => {
  const {s, choose, boot, idle, records} = setup(t)
  s.platform = 'aliyun'
  const workspace = randomUUID() + ':root'
  await choose(workspace)
  s.failure = ''
  const q = await boot()
  const id = q.rows()[0].id
  let selected = randomUUID() + ':root'
  s.list = parent => parent === '@spaces' ? [
    {id:selected, spaceId:selected, space:true, folder:true, name:s.platform}
  ] : []
  q.start(id)
  await idle(q)
  assert.equal(s.submissions, 0)
  selected = workspace
  q.start(id)
  await idle(q)
  assert.equal(s.submissions, 1)
  assert.equal(records().length, 0)
})
