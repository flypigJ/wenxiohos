// Cold restarts share only an in-memory SQLite database. Exercise metadata
// and rapid receipts without reading or creating file content or any account.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID, createHash } from 'node:crypto'
import { DatabaseSync } from 'node:sqlite'
import { driveFixture, loadDrive } from './support/drive.mjs'

const tick = () => new Promise(resolve => setImmediate(resolve))
const modules = ['Capabilities.ts', 'copy/CopyPolicy.ets', 'copy/CopySource.ets', 'copy/DriveCopy.ets',
  'copy/CopyTree.ets', 'uploads/UploadFile.ets', 'uploads/UploadTask.ets', 'uploads/CopyCheckpoint.ets',
  'uploads/CopyRecovery.ets', 'uploads/UploadQueue.ets']

function setup(t, from = 'uc', to = 'pan123') {
  const sqlite = new DatabaseSync(':memory:')
  t.after(() => sqlite.close())
  const owner = randomUUID(), target = randomUUID()
  const context = {getApplicationContext: () => ({on(_, cb) {s.lifecycle = cb}, off() {}})}
  const root = {id:'d10', folder:true, bytes:0, name:'root', download:'private-url', grant:'private-grant'}
  const entries = ['a','b'].map((name, i) => ({name, id:'source-' + name, folder:false, bytes:10 + i, modified:1,
    md5:(i + 1).toString().repeat(32), download:'private-url', grant:'private-grant'}))
  if (from === 'ctfile') for (const row of [root, ...entries]) row.spaceId = '7'
  const s = {owner, root, entries, writes:[], verified:[], checks:[], workspaces:[], phase:'before',
    sourceSubject: 'source', targetSubject: 'destination', verifiedOwners:true, uploadOpens:0, targetRows:[], metadata:0}
  const db = {
    executeSql(sql) {sqlite.exec(sql)},
    querySql(sql) {
      const rows = sqlite.prepare(sql).all().map(Object.values)
      let i = -1
      return {goToNextRow: () => ++i < rows.length, getString: n => rows[i][n], close() {}}
    },
    executeSync(sql, args = []) {
      if (s.eraseFailure && sql.startsWith('DELETE FROM copies WHERE id')) throw new Error('disk')
      if (s.storageFailure && sql.startsWith('INSERT OR REPLACE INTO receipts')) throw new Error('disk')
      sqlite.prepare(sql).run(...args)
    },
    beginTransaction() {sqlite.exec('BEGIN')}, commit() {sqlite.exec('COMMIT')}, rollBack() {sqlite.exec('ROLLBACK')}
  }
  s.saved = () => ['copies', 'receipts'].flatMap(table => sqlite.prepare('SELECT * FROM ' + table).all())
  const binding = {ownerId:target, platform:to, valid:() => s.owner === owner}
  const env = {
    LocalRecovery: {open: async () => undefined},
    relationalStore:{SecurityLevel:{S4:4}, getRdbStore(_, config) {
      assert.equal(config.encrypt, true)
      assert.equal(config.allowRebuild, false)
      if (s.readFailure) throw new Error('disk')
      if (s.waitForStorage) return s.waitForStorage.then(() => db)
      return db
    }},
    UploadRow:null, UploadSelection:class {}, deviceInfo:{sdkApiVersion:26},
    setInterval: () => 1, clearInterval() {}, Queue:{options: () => ({wifi:false})},
    hash:{createHash(kind) {
      const hash = createHash(kind)
      return {update(bytes) {hash.update(Buffer.from(bytes))}, digest:() => hash.digest('hex')}
    }},
    AccountStore:{
      ownerId: id => id === from ? s.owner : target, ownerAvailable: (_, id) => id === target,
      watching: () => binding.valid, watchCopy: b => b.valid, canRelogin: () => s.verifiedOwners,
      active: () => ({subject:'source'}), verifyCopy: (b, subject) => b === binding && subject === 'destination',
      bindCopy(platform, id, source) {
        assert.deepEqual([platform, id, source], [to, target, from])
        return binding
      }
    },
    DriveLogin:{async open(platform, selected) {
      assert.equal(selected, platform === from ? undefined : binding)
      return {
        async connect(_, space) { if (platform === 'ctfile') s.workspaces.push(space) },
        readWorkspace: () => s.space ?? '7',
        async list(parent) {
          if (s.wait) await s.wait
          return platform === from ? (parent === '0' ? [root] : entries) : s.targetRows
        },
        async transferMd5() { s.metadata++; return s.contentMd5 ?? '' },
        async identify() {
          s.checks.push(platform)
          return platform === from ? s.sourceSubject : s.targetSubject
        },
        close() {}
      }
    }},
    uploadAccess: async () => { s.uploadOpens++; return 'private-credential' }, uploadParent: async (_, parent) => parent, uploadError: reason => reason,
    UploadSession:class {
      constructor(_, parent) {this.parent = parent}
      set submitted(value) {
        if (value && !this.sent) this.beforeSubmit?.()
        if (!value && this.sent && !this.reservation) this.afterDecline?.()
        this.sent = value
      }
      get submitted() {return this.sent}
      check() {}
      async checkAccount() {}
      close() {}
      async copyVacancy() {return true}
      async directory(name, previous) {
        if (!previous) {
          this.submitted = true
          s.writes.push(name)
        } else if (previous !== '31' || s.replacedDirectory) throw new Error('replaced')
        return {id:'31'}
      }
      async verifyCompleted(name, size, identity, digest) {
        s.verified.push([name,size,identity,digest])
        if (s.replacedFile) throw new Error('replaced')
      }
    },
    supportsRapid: () => true,
    async reuseOriginal(session, file) {
      if (file.name === 'b' && s.phase === 'before') throw new Error('network')
      session.submitted = true
      if (file.name === 'b' && s.phase === 'declined') {
        session.submitted = false
        throw new Error('network')
      }
      if (s.phase === 'crash-at-confirm') s.storageFailure = true
      s.writes.push(file.name)
      if (file.name === 'b' && s.phase === 'during') throw new Error('network')
      return 'remote-' + file.name
    }
  }
  s.restart = async () => {
    const {UploadQueue:q, DriveCopy, CopyTree} = loadDrive(modules, ['UploadQueue','DriveCopy','CopyTree'], env)
    DriveCopy.prototype.prepare = async function (check, _, reuse) {
      check()
      await reuse(s.sentMd5 ?? (this.name === 'b' ? '2' : '1').repeat(32))
    }
    if (s.cleanupFailure) DriveCopy.prototype.dispose = async () => {throw new Error('cleanup')}
    s.pick = () => q.pick(context, to, '0')
    s.share = () => q.copy(context, to, '0', [{...entries[1],valid:binding.valid}], '', binding)
    await q.restore(context)
    q.setConcurrency(1)
    s.q = q
    s.enqueue = () => q.copy(context, to, '0', [new CopyTree(context, from, '0', root, false, binding.valid, binding)], '', binding)
    s.single = (parent = '0') => q.copy(context, to, parent,
      [new DriveCopy(context, from, root.id, entries[1], false, binding.valid, binding)], '', binding)
    s.resume = async () => {
      const id = q.rows()[0].id
      q.start(id)
      q.start(id)
      await tick()
    }
  }
  return s
}

async function interrupted(t, from) {
  const s = setup(t, from)
  await s.restart()
  await s.enqueue()
  await tick()
  assert.deepEqual(s.writes, ['root','a'])
  assert.equal(s.q.rows()[0].completed, 1)
  assert.doesNotMatch(JSON.stringify(s.saved()), /private-|source-[ab]|11111111111111111111111111111111/)
  s.phase = 'ok'
  await s.restart()
  assert.equal(s.q.rows()[0].active, false)
  assert.equal(s.q.rows()[0].done, 10)
  assert.deepEqual(s.checks, [])
  return s
}

test('cold restore is inert, rebinds both owners and skips confirmed files regardless of list order', async t => {
  const s = await interrupted(t)
  await assert.rejects(s.enqueue(), /repeat/)
  s.entries.reverse()
  await s.resume()
  assert.deepEqual(s.checks, ['uc','pan123'])
  assert.deepEqual(s.verified, [['a',10,'remote-a','1'.repeat(32)]])
  assert.deepEqual(s.writes, ['root','a','b'])
  assert.equal(s.q.rows()[0].finished, true)
  assert.deepEqual(s.saved(), [])
})

test('local uploads and share copies wait for recovery and respect previous unconfirmed names after read errors', async t => {
  const s = setup(t)
  await s.restart()
  s.phase = 'during'
  await s.single()
  await tick()
  assert.deepEqual(s.writes, ['b'])
  s.readFailure = true
  await assert.rejects(s.restart(), /disk/)
  await assert.rejects(s.pick(), /无法读取复制进度/)
  await assert.rejects(s.share(), /无法读取复制进度/)
  s.readFailure = false
  let read
  s.waitForStorage = new Promise(resolve => { read = resolve })
  let ended = false
  const pending = assert.rejects(s.share().finally(() => { ended = true }), /pending/)
  await tick()
  assert.equal(ended, false)
  read()
  await pending
  assert.deepEqual(s.writes, ['b'])
})

test('a lost receipt keeps the root locked and never resubmits after a restart', async t => {
  const s = setup(t)
  await s.restart()
  s.phase = 'during'
  await s.enqueue()
  await tick()
  assert.deepEqual(s.writes, ['root','a','b'])
  await s.restart()
  assert.equal(s.q.rows()[0].retryable, false)
  assert.equal(s.q.rows()[0].uncertain, true)
  await s.resume()
  await assert.rejects(s.enqueue(), /pending/)
  assert.deepEqual(s.checks, [])
  assert.deepEqual(s.writes, ['root','a','b'])
})

test('acknowledging a folder releases only its own root and child claims after the journal commits', async t => {
  for (const cold of [false, true]) {
    const s = setup(t)
    await s.restart()
    s.phase = 'during'
    await s.enqueue()
    await tick()
    if (cold) await s.restart()
    const row = s.q.rows()[0]
    assert.ok(row.uncertain && row.acknowledge)
    const data = s.saved().map(value => JSON.parse(value.state))
    const root = data.find(value => value.folder).target
    const nested = data.find(value => value.bytes === -1).target
    assert.notEqual(root, nested)
    const locks = s.q.unconfirmed
    assert.ok(locks.has(root) && locks.has(nested))
    locks.hold('other', nested)
    locks.hold('other', 'elsewhere')
    s.q.remove(row.id)
    assert.equal(s.q.rows().length, 1)
    s.eraseFailure = true
    s.q.remove(row.id, true)
    assert.equal(s.q.rows().length, 1)
    assert.ok(locks.has(root) && locks.has(nested))
    s.eraseFailure = false
    s.q.remove(row.id, true)
    assert.deepEqual(s.q.rows(), [])
    assert.deepEqual(s.saved(), [])
    assert.equal(locks.has(root), false)
    assert.ok(locks.has(nested) && locks.has('elsewhere'))
    locks.release('other')
    assert.equal(locks.has(nested), false)
    assert.deepEqual(s.writes, ['root','a','b'])
  }
})

test('a merged folder blocked before submission does not inherit the unresolved child receipt', async t => {
  const s = setup(t)
  await s.restart()
  s.phase = 'during'
  await s.single('31')
  await tick()
  const old = s.q.rows()[0]
  assert.ok(old.uncertain && old.acknowledge)
  s.phase = 'ok'
  await s.enqueue()
  await tick()
  const folder = s.q.rows().find(item => item.folder)
  assert.equal(folder.uncertain, false)
  assert.equal(folder.retryable, true)
  assert.deepEqual(s.writes, ['b','root','a'])
  s.q.remove(old.id, true)
  await tick()
  assert.deepEqual(s.writes, ['b','root','a'])
  s.q.start(folder.id)
  await tick()
  assert.equal(s.q.rows()[0].finished, true)
  assert.deepEqual(s.writes, ['b','root','a','b'])
})

test('an explicit miss releases only a provisional marker and a single file can continue manually', async t => {
  const s = setup(t)
  s.phase = 'declined'
  await s.restart()
  await s.single()
  await tick()
  assert.equal(s.saved().length, 1)
  await s.restart()
  assert.equal(s.q.rows()[0].retryable, true)
  assert.deepEqual(s.writes, [])
  s.phase = 'ok'
  await s.resume()
  assert.deepEqual(s.writes, ['b'])
  assert.deepEqual(s.saved(), [])
})

test('a lost database acknowledgement after a write cannot unlock or resubmit the single file', async t => {
  const s = setup(t)
  s.phase = 'crash-at-confirm'
  await s.restart()
  await s.single()
  await tick()
  s.storageFailure = false
  await s.restart()
  assert.equal(s.q.rows()[0].uncertain, true)
  await s.resume()
  assert.deepEqual(s.writes, ['b'])
  assert.deepEqual(s.checks, [])
})

test('a confirmed single file with a cleanup error keeps the warning and cannot be sent twice', async t => {
  const s = setup(t)
  s.phase = 'ok'
  s.cleanupFailure = true
  await s.restart()
  await s.single()
  await tick()
  assert.equal(s.q.rows()[0].error, 'copy-cleanup')
  assert.equal(s.q.rows()[0].retryable, false)
  assert.deepEqual(s.saved(), [])
  await s.resume()
  assert.deepEqual(s.writes, ['b'])
})

test('changed accounts, changed source content and replaced target receipts all stop before a new write', async t => {
  const s = await interrupted(t)
  const owner = s.owner
  s.owner = randomUUID()
  assert.deepEqual(s.q.rows(), [])
  s.owner = owner
  for (const field of ['sourceSubject', 'targetSubject', 'replacedDirectory', 'replacedFile']) {
    const original = s[field]
    s[field] = 'changed'
    await s.resume()
    assert.ok(s.q.rows()[0].error, field)
    assert.deepEqual(s.writes, ['root','a'], field)
    s[field] = original
  }
  s.entries[0].md5 = '3'.repeat(32)
  await s.resume()
  assert.equal(s.q.rows()[0].error, 'copy-changed')
  assert.deepEqual(s.writes, ['root','a'])
})

test('switching the source hides a live interrupted job and the finished row from other users', async t => {
  const s = setup(t)
  const original = s.owner
  await s.restart()
  await s.enqueue()
  await tick()
  s.owner = randomUUID()
  s.q.refreshCopies()
  assert.deepEqual(s.q.rows(), [])
  s.owner = original
  s.phase = 'ok'
  s.q.refreshCopies()
  assert.equal(s.q.rows()[0].retryable, true)
  await s.resume()
  assert.equal(s.q.rows()[0].finished, true)
  s.owner = randomUUID()
  assert.deepEqual(s.q.rows(), [])
})

test('non-default CTFile source space survives a restart and a redirected space is refused', async t => {
  const s = await interrupted(t, 'ctfile')
  s.space = '8'
  await s.resume()
  assert.equal(s.q.rows()[0].error, 'space')
  assert.deepEqual(s.writes, ['root','a'])
  s.space = '7'
  await s.resume()
  assert.deepEqual(s.writes, ['root','a','b'])
  assert.deepEqual(s.workspaces, ['7','7','7','7'])
})

test('removing a pending recheck cannot resurrect it, and clearing the queue erases the encrypted book', async t => {
  const s = await interrupted(t)
  let settle
  s.wait = new Promise(resolve => {settle = resolve})
  await s.resume()
  assert.equal(s.q.rows()[0].active, true)
  s.q.remove(s.q.rows()[0].id)
  settle()
  await tick()
  assert.deepEqual(s.q.rows(), [])
  assert.deepEqual(s.saved(), [])
  assert.deepEqual(s.writes, ['root','a'])
  s.phase = 'before'
  await s.enqueue()
  await tick()
  assert.ok(s.saved().length)
  s.q.forgetCopies()
  assert.deepEqual(s.saved(), [])
  assert.deepEqual(s.q.rows(), [])
})

test('failure to commit the submitting marker blocks the write, unverified owners leave no archive', async t => {
  const s = setup(t)
  await s.restart()
  s.storageFailure = true
  await s.enqueue()
  await tick()
  assert.deepEqual(s.writes, [])
  assert.match(s.q.rows()[0].error, /保存复制进度/)
  s.q.remove(s.q.rows()[0].id)
  s.verifiedOwners = false
  await s.enqueue()
  await tick()
  assert.deepEqual(s.saved(), [])
  assert.deepEqual(s.writes, ['root','a'])
})

async function lostSingle(t, from = 'uc', to = 'pan123', sentMd5) {
  const s = setup(t, from, to)
  s.phase = 'during'
  s.sentMd5 = sentMd5
  await s.restart()
  await s.single()
  await tick()
  assert.deepEqual(s.writes, ['b'])
  assert.equal(s.saved().length, 2)
  assert.doesNotMatch(JSON.stringify(s.saved()), /private-|source-b|22222222222222222222222222222222/)
  await s.restart()
  const row = s.q.rows()[0]
  assert.equal(row.retryable, false)
  assert.equal(row.uncertain, true)
  s.check = () => s.q.checkReceipt(row.id)
  s.targetRows = [{...s.entries[1], id:'42'}]
  s.uploadOpens = 0
  return s
}

test('lost receipt can be resolved after a restart by a read-only comparison, never by resume', async t => {
  for (const from of ['uc', 'quark']) {
    const s = await lostSingle(t, from)
    const id = s.q.rows()[0].id
    assert.equal(s.q.rows()[0].checkable, true)
    const events = []
    const stop = s.q.watch(rows => events.push(rows[0]?.active))
    await s.q.resumeAll([id], () => true)
    await s.resume()
    assert.deepEqual(s.checks, [])
    await Promise.all([s.check(), s.check()])
    stop()
    assert.equal(events.includes(true), true)
    assert.equal(events.at(-1), false)
    assert.deepEqual(s.checks, [from, 'pan123'])
    assert.deepEqual(s.saved(), [])
    assert.equal(s.uploadOpens, 0)
    const verified = s.q.rows()[0]
    assert.equal(verified.finished, true)
    assert.equal(verified.uncertain, false)
    assert.equal(verified.done, 11)
    assert.equal(verified.completed, 1)
    assert.match(verified.phase, /核对/)
    await s.resume()
    await s.check()
    assert.deepEqual(s.writes, ['b'])
    const owner = s.owner
    s.owner = randomUUID()
    assert.deepEqual(s.q.rows(), [])
    s.owner = owner
    s.q.remove(id)
    assert.deepEqual(s.q.rows(), [])
    await s.restart()
    assert.deepEqual(s.q.rows(), [])
  }
})

test('read-only reconciliation rejects ambiguous, denied or weak matches, account changes and store failure', async t => {
  const s = await lostSingle(t)
  const good = s.targetRows[0]
  const initial = s.saved()
  for (const rows of [[], [good, {...good,id:'43',name:'B'}], [good,{...good,name:'other'}],
    ...[{md5:undefined}, {md5:'0'.repeat(32)}, {md5:'1'.repeat(32)}, {name:'B'}, {folder:true},
      {id:''}, {readOnly:true}, {downloadBlocked:true}, {bytes:12}, {exactBytes:false}]
      .map(change => [{...good,...change}])]) {
    s.targetRows = rows
    await s.check()
    assert.equal(s.q.rows()[0].uncertain, true)
    assert.match(s.q.rows()[0].error, /核实/)
    assert.deepEqual(s.saved(), initial)
  }
  s.targetRows = [good]
  for (const field of ['sourceSubject','targetSubject','eraseFailure']) {
    const old = s[field]
    s[field] = 'changed'
    await s.check()
    assert.equal(s.q.rows()[0].uncertain, true, field)
    assert.deepEqual(s.saved(), initial)
    s[field] = old
  }
  s.entries[1].modified++
  await s.check()
  assert.equal(s.q.rows()[0].uncertain, true)
  assert.equal(s.uploadOpens, 0)
  assert.deepEqual(s.saved(), initial)
  await assert.rejects(s.single(), /pending/)
  assert.deepEqual(s.writes, ['b'])
})

test('a successful read-only receipt check cannot unlock a different job at the same name', async t => {
  const s = await lostSingle(t)
  const target = JSON.parse(s.saved()[0].state).target
  const locks = s.q.unconfirmed
  locks.hold('other', target)
  await s.check()
  assert.ok(s.q.rows()[0].finished)
  assert.ok(locks.has(target))
  await assert.rejects(s.single(), /pending/)
  locks.release('other')
  assert.equal(locks.has(target), false)
  assert.deepEqual(s.writes, ['b'])
})

test('a delayed acknowledgement cannot remove a busy, hidden or successfully checked copy', async t => {
  const s = await lostSingle(t)
  const {id} = s.q.rows()[0]
  const original = s.owner
  s.owner = randomUUID()
  s.q.remove(id, true)
  s.owner = original
  assert.equal(s.saved().length, 2)
  let done
  s.wait = new Promise(resolve => { done = resolve })
  const checking = s.check()
  await tick()
  s.q.remove(id, true)
  assert.equal(s.saved().length, 2)
  done()
  await checking
  s.q.remove(id, true)
  assert.ok(s.q.rows()[0].finished)
  assert.deepEqual(s.writes, ['b'])
})

test('a Baidu receipt requires verified full file metadata, and a mismatch with submitted bytes is never accepted', async t => {
  const s = await lostSingle(t, 'uc', 'baidu')
  s.targetRows[0].id = '/b'
  s.targetRows[0].grant = '83'
  await s.check()
  assert.equal(s.q.rows()[0].uncertain, true)
  s.contentMd5 = s.entries[1].md5
  await s.check()
  assert.equal(s.metadata, 2)
  assert.equal(s.q.rows()[0].finished, true)
  assert.equal(s.uploadOpens, 0)
  const wrong = await lostSingle(t, 'uc', 'pan123', '3'.repeat(32))
  await wrong.check()
  assert.equal(wrong.q.rows()[0].uncertain, true)
  assert.deepEqual(wrong.writes, ['b'])
})

test('an unavailable Aliyun file cannot authorize a rapid copy or settle a lost receipt by its declared digest', async t => {
  const s = setup(t, 'uc', 'aliyun')
  s.phase = 'during'
  await s.restart()
  await s.single('11:root')
  await tick()
  await s.restart()
  const {id} = s.q.rows()[0]
  const {Aliyun, copySelection} = loadDrive(['drives/Aliyun.ets', 'uploads/UploadFile.ets', 'copy/CopyPolicy.ets'],
    ['Aliyun', 'copySelection'], {signDevice: async () => ({signature:'fixture',publicKey:'fixture'})})
  const listing = {drive_id:'11', parent_file_id:'root', type:'file', file_id:'uploaded', name:'b',
    size:11, content_hash_name:'md5', content_hash:s.entries[1].md5}
  const states = ['uploading', 'failed', null, 'available']
  const {drive} = driveFixture(Aliyun, 'aliyun', [{user_id:'destination', resource_drive_id:'11'}, {result:true},
    ...states.map(status => ({items:[{...listing,status}]})), {items:[listing]}], {subject:'destination'})
  for (const status of states) {
    s.targetRows = await drive.list('11:root')
    await s.q.checkReceipt(id)
    const valid = status === 'available'
    assert.equal(s.q.rows()[0].finished, valid)
    assert.equal(s.saved().length, valid ? 0 : 2)
    assert.equal(copySelection(s.targetRows[0], 'aliyun'), valid)
    assert.equal(s.targetRows[0].md5, valid ? listing.content_hash : undefined)
  }
  const [legacy] = await drive.list('11:root')
  assert.ok(copySelection(legacy, 'aliyun'))
  assert.equal(legacy.md5, listing.content_hash)
  assert.deepEqual(s.writes, ['b'])
})

test('pause, background and changed owner cancel an in-flight receipt check and keep the original reservation', async t => {
  for (const mode of ['pause','background','account']) {
    const s = await lostSingle(t)
    const original = s.owner
    const id = s.q.rows()[0].id
    let done
    s.wait = new Promise(resolve => { done = resolve })
    const check = s.check()
    await tick()
    assert.equal(s.q.rows()[0].active, true)
    if (mode === 'pause') s.q.pause(id)
    if (mode === 'background') s.lifecycle.onApplicationBackground()
    if (mode === 'account') s.owner = randomUUID()
    done()
    await check
    if (mode === 'background') s.lifecycle.onApplicationForeground()
    s.owner = original
    assert.equal(s.q.rows()[0].active, false)
    assert.equal(s.q.rows()[0].uncertain, true)
    assert.equal(s.uploadOpens, 0)
    assert.equal(s.saved().length, 2)
    assert.deepEqual(s.writes, ['b'])
  }
})
