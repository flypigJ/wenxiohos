// Existing source module names and sizes supply the scalar input to the
// report. No file is generated, transferred or opened by the upload code.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { statSync } from 'node:fs'
import { loadDrive } from './support/drive.mjs'

const noop = () => {}
const modules = ['UploadFile.ets', 'UploadTask.ets', 'UploadQueue.ets'].map(name => 'uploads/' + name)
const names = ['UploadQueue.ets', 'UploadTask.ets', 'UploadFile.ets', 'UploadSelection.ets']
const metadata = names.map(name => ({ name,
  bytes: statSync(new URL('../entry/src/main/ets/cloud/uploads/' + name, import.meta.url)).size }))

function batch(outcomes, personal = true) {
  const state = {current: true, outcomes, attempts: [], sent: [], active: []}
  const current = () => state.current
  const target = {valid:current, platform:'pan123', ownerId:Symbol()}
  const {UploadTask, UploadQueue:q, uploadKey} = loadDrive(modules, ['UploadTask', 'UploadQueue', 'uploadKey'], {
    UploadRow:null, UploadSelection:class {}, supportsRapid: () => true, uploadAccess: async () => String(metadata.length),
    deviceInfo:{sdkApiVersion:26},
    hash: {createHash(name) {
      const digest = createHash(name)
      return {update: bytes => digest.update(new Uint8Array(bytes)), digest: () => digest.digest('hex')}
    }},
    fs: {close: noop, stat: async fd => ({size:fd, isFile:()=>true, isSymbolicLink:()=>false})},
    UploadSession: class {
      constructor(_, parent) {this.parent = parent}
      copyVacancy(name) {return outcomes[names.indexOf(name)] !== 'skip'}
      verifyCompleted() {}
      check() {}
      checkAccount() {}
      close() {}
    },
    reuseOriginal: async session => {session.submitted = true; return 'confirmed'},
    uploadError: reason => reason === 'copy-network' ? '读取来源网盘失败' : '请核对目标目录'
  })
  const root = {name:'cloud', identity:'', verify:noop}
  const child = {name:'uploads', identity:'', parent:root, verify:noop}
  const files = metadata.slice(0, outcomes.length).map(({name,bytes}, i) => {
    const source = {
      name, bytes, valid: current, dispose:noop, cancel:noop,
      async prepare(check, progress, reuse) {
        state.attempts.push(i)
        check()
        if (outcomes[i] === 'rapid') {
          await reuse('')
          return
        }
        progress(Math.floor(bytes / 2))
        if (outcomes[i] === 'fail') throw new Error('private failure text')
        return {fd:bytes}
      }
    }
    return { name, parent:child, identity: '', source, verify:noop }
  })
  const plan = {directories:[root, child], files, total:files.reduce((sum,x) => sum+x.source.bytes,0)}
  const folder = {folder:true, name:root.name, bytes:0, valid:current, cancel:noop, dispose:noop, scan:async()=>plan,
    origin:()=>personal ? {ownerId:Symbol()} : undefined}
  const task = new UploadTask('active', target.platform, '0', folder, uploadKey(target.platform + '\n' + metadata.length), current,
    q.unconfirmed, '', '', target)
  task.bindDirectory = async node => {node.identity = node.remote = node.name}
  UploadTask.prototype.send = async function(session, _, stat, __, publish) {
    const index = names.indexOf(this.name)
    state.sent.push(index)
    session.submitted = true
    this.phase = '正在上传'
    this.done = Math.floor(stat.size / 3)
    publish()
    if (outcomes[index] === 'pending') throw new Error('network')
    return this.name
  }
  q.jobs = [task]
  const run = async () => {
    task.start()
    await task.run(() => {
      const report = q.details(task.id, 0, 100, 'running')
      if (report?.total) state.active.push(report.items)
    },noop,{acquire:async()=>true,release:noop,cancel:noop,stopGroup:noop})
  }
  return {state, task, q, files, run}
}

test('a mixed folder exposes relative paths, phase progress, sanitized errors and successful methods only on demand', async () => {
  const {q,task,state,run} = batch(['rapid', 'relay', 'skip', 'fail'])
  assert.equal(q.details(task.id), undefined)
  await run()
  const snapshot = q.rows()[0]
  assert.equal(snapshot.detailCount, 4)
  assert.ok(!JSON.stringify(snapshot).includes(names[0]))
  const page = q.details(task.id)
  assert.deepEqual(page.items.map(row => row.path), names.map(name => 'uploads/' + name))
  assert.deepEqual(page.items.map(row => row.status), ['success','success','skipped','failed'])
  assert.deepEqual([page.rapid, page.uploaded, page.skipped, page.failed, page.uncertain], [1,1,1,1,0])
  assert.equal(page.items[3].error, '读取来源网盘失败')
  assert.ok(!JSON.stringify(page).includes('private failure text'))
  const progress = state.active.flat().filter(x => x.index === 1)
  assert.ok(progress.some(x => x.phase === '正在下载' && x.done === Math.floor(x.total/2)))
  assert.ok(progress.some(x => x.phase === '正在上传' && x.done === Math.floor(x.total/3)))
  page.items[0].path = ''
  assert.equal(q.details(task.id).items[0].path, 'uploads/' + names[0])
  assert.equal(q.details(task.id, 0, 1, 'failed').items[0].index, 3)
  assert.equal(q.details(task.id, 1, 2, 'success').items[0].index, 1)
  assert.equal(q.details(task.id, 0, 1, 'missing'), undefined)
  assert.equal(q.details(task.id, -1), undefined)
  state.outcomes[3] = 'relay'
  await run()
  const retried = q.details(task.id)
  assert.deepEqual([retried.rapid, retried.uploaded, retried.skipped, retried.failed], [1,2,1,0])
  assert.deepEqual(state.attempts, [0,1,3,3])
  assert.equal(task.finished, true)
  state.current = false
  assert.equal(q.details(task.id), undefined)
  assert.equal(q.rows()[0].detailCount, undefined)
})

test('an unconfirmed submission follows its interrupted job id only while its original binding is valid', async () => {
  const {q,task,state,run} = batch(['pending'])
  await run()
  assert.equal(task.uncertain, true)
  const previous = task.snapshot()
  task.journal = {}
  let interrupted = false
  q.recovery = {shows:()=>true, detailId:()=> 'interrupted', busy:()=>false,
    retire:()=>interrupted = true, rows:()=>interrupted ? [{...previous,id:'interrupted',detailCount:undefined}] : []}
  q.collect()
  assert.equal(q.details(task.id), undefined)
  assert.equal(q.rows()[0].detailCount, 1)
  const page = q.details('interrupted')
  assert.equal(page.uncertain, 1)
  assert.equal(page.items[0].status, 'uncertain')
  state.current = false
  q.refreshCopies()
  assert.equal(q.details('interrupted'), undefined)
  assert.equal(q.rows()[0].detailCount, undefined)
})

test('private names need a live authorization and confirmed old files have no invented transfer method', async () => {
  const transient = batch(['relay'], false)
  await transient.run()
  assert.ok(transient.state.active.length)
  assert.equal(transient.q.details(transient.task.id), undefined)
  const {q,task,run,files} = batch(['relay'])
  files[0].identity = 'verified'
  task.completed = 1
  task.verified = files[0].source.bytes
  await run()
  const page = q.details(task.id)
  assert.equal(page.items[0].phase, '已完成')
  assert.equal(page.rapid + page.uploaded, 0)
  q.remove(task.id)
  assert.equal(q.details(task.id), undefined)
})

test('the 3000-entry report returns bounded copies and no per-entry data in list refreshes', async () => {
  const {q,task,run} = batch(['relay'])
  await run()
  const report = task.folderReport()
  report.rows = Array(3000).fill(report.rows[0])
  assert.equal(q.rows()[0].detailCount, 3000)
  assert.equal(q.details(task.id).items.length, 50)
  assert.equal(q.details(task.id, 0, 500).items.length, 100)
  assert.equal(q.details(task.id, 2999, 500).items.length, 1)
  const none = q.details(task.id, 0, 50, 'failed')
  assert.equal(none.total, 0)
  assert.equal(none.uploaded, 3000)
  assert.deepEqual(none.items, [])
})
