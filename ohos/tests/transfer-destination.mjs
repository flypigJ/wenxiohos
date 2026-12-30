// Queue transitions only. The boundary hands back opaque IDs and commit events;
// no accounts, names, paths, files, directories or platform access are needed.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const load = new Function('DownloadDestination', stripTypeScriptTypes(
  read('TransferModel.ts') + '\n' + read('Queue.ets'), {mode: 'transform'}
) + '\nreturn {Queue, Delivery, Download, Phase, recoverDelivery, assignFolder, deliveryNote}')

function state() {
  const events = []
  const boundary = {
    choose: async () => ({id: 'next'}),
    release: async token => { events.push('release ' + token.id) },
    save: async (_context, token, _item, current, commit) => {
      assert.equal(current(), true)
      commit('')
      events.push('commit ' + (token?.id ?? 'system'))
    }
  }
  const app = load(boundary)
  const {Queue, Download, assignFolder} = app
  Queue.initialized = true
  Queue.foreground = true
  Queue.options().downloadFolder = 'first'
  Queue.index.folders = [{id: 'first'}]
  Queue.save = () => true
  const task = phase => {
    const row = new Download()
    assignFolder(row, Queue.options().downloadFolder)
    row.phase = phase
    Queue.index.items.push(row)
    return row
  }
  const drain = async () => {
    Queue.scheduleDelivery()
    for (let i = 0; Queue.copying && i < 20; i++) await new Promise(resolve => setImmediate(resolve))
    assert.equal(Queue.copying, false)
  }
  return {...app, task, events, boundary, drain}
}

test('new tasks only keeps the previous grant until its last pending task finishes', async () => {
  const {Queue, Phase, task, events, drain} = state()
  const first = task(Phase.Paused)
  assert.ok(await Queue.changeFolder(false, [], () => true))
  const next = task(Phase.Done)
  await drain()
  assert.deepEqual(events, ['commit next'])
  assert.equal(first.folderId, 'first')
  assert.equal(next.folderId, undefined)
  first.phase = Phase.Done
  await drain()
  await drain()
  assert.deepEqual(events, ['commit next', 'commit first', 'release first'])
})

test('scope applies to the announced incomplete set and skips intervening completions', async () => {
  const {Queue, Phase, task, boundary, drain, events} = state()
  const complete = task(Phase.Running)
  const retry = task(Phase.Failed)
  task(Phase.Invalid)
  task(Phase.Lost)
  const scope = Queue.unfinished()
  assert.deepEqual(scope, [complete, retry])
  let later
  boundary.choose = async () => {
    complete.phase = Phase.Done
    later = task(Phase.Ready)
    return {id: 'next'}
  }
  await Queue.changeFolder(false, scope, () => true)
  await drain()
  assert.deepEqual(events, ['commit first'])
  assert.equal(later.folderId, 'first')
  assert.equal(retry.folderId, 'next')
  assert.equal(retry.phase, Phase.Failed)
  assert.ok(await Queue.changeFolder(true, Queue.unfinished(), () => true))
  await drain()
  assert.equal(retry.delivery, 'pending')
  assert.equal(later.delivery, 'pending')
  assert.ok(retry.systemFolder && later.systemFolder)
  assert.equal(Queue.options().downloadFolder, undefined)
  assert.equal(Queue.index.folders.length, 0)
  assert.deepEqual(events, ['commit first', 'release first', 'release next'])
})

test('late return, cancelled picker and index failure never replace a previous choice', async () => {
  const {Queue, Phase, task, boundary, events, drain} = state()
  const row = task(Phase.Waiting)
  const choose = boundary.choose
  boundary.choose = async () => undefined
  assert.equal(await Queue.changeFolder(false, [row], () => true), false)
  let current = true
  boundary.choose = async () => { current = false; return choose() }
  assert.equal(await Queue.changeFolder(false, [row], () => current), false)
  boundary.choose = choose
  Queue.save = () => false
  await assert.rejects(Queue.changeFolder(false, [row], () => true), /index/)
  await drain()
  assert.equal(Queue.options().downloadFolder, 'first')
  assert.equal(row.folderId, 'first')
  assert.deepEqual(events, ['release next', 'release next'])
})

test('commit records precede side effects and uncertain outcomes never retry automatically', async () => {
  const {Queue, Delivery, Phase, task, boundary, drain, recoverDelivery} = state()
  const row = task(Phase.Done)
  let saved, calls = 0
  Queue.save = () => { saved = JSON.parse(JSON.stringify(row)); return true }
  boundary.save = async (_context, _token, _row, _current, commit) => {
    calls++
    commit('')
    assert.equal(saved.delivery, Delivery.Saving)
    recoverDelivery(saved, Queue.index.folders)
    assert.equal(saved.delivery, Delivery.Review)
    throw Error('uncertain')
  }
  await drain()
  assert.equal(row.delivery, Delivery.Review)
  assert.equal(row.phase, Phase.Done)
  await drain()
  assert.equal(calls, 1)
})

test('revoked access and failed intent journals keep a completed sandbox task', async () => {
  for (const denied of [true, false]) {
    const {Queue, Delivery, Phase, task, boundary, drain, deliveryNote} = state()
    const row = task(Phase.Done)
    let calls = 0
    Queue.save = () => denied
    boundary.save = async (_context, _token, _row, _current, commit) => {
      calls++
      if (denied) throw Error('revoked')
      commit('')
      calls++
    }
    await drain()
    await drain()
    assert.equal(calls, 1)
    assert.equal(row.phase, Phase.Done)
    assert.equal(row.delivery, Delivery.Failed)
    assert.match(deliveryNote(row), /应用内/)
  }
})

test('a completion during revocation wakes the serial consumer again', async () => {
  const {Queue, Phase, task, boundary, drain, events} = state()
  const row = task(Phase.Ready)
  boundary.release = async () => {
    row.phase = Phase.Done
    Queue.scheduleDelivery()
  }
  await Queue.changeFolder(false, [row], () => true)
  await drain()
  assert.deepEqual(events, ['commit next'])
})

test('removing a task during staging invalidates the publication guard', async () => {
  const {Queue, Phase, task, boundary, drain, events} = state()
  const row = task(Phase.Done)
  let observed
  boundary.save = async (_context, _token, _item, current) => {
    observed = [current()]
    Queue.index.items = []
    observed.push(current())
    throw Error('cancelled')
  }
  await drain()
  assert.deepEqual(observed, [true, false])
  assert.equal(Queue.index.items.includes(row), false)
  assert.deepEqual(events, [])
})

test('reset for new tasks leaves old assignments available for a later explicit reset', async () => {
  const {Queue, Phase, task, drain, events} = state()
  const old = task(Phase.Paused)
  assert.ok(await Queue.changeFolder(true, [], () => true))
  assert.equal(Queue.options().downloadFolder, undefined)
  assert.equal(old.folderId, 'first')
  const later = task(Phase.Ready)
  assert.equal(later.folderId, undefined)
  assert.ok(await Queue.changeFolder(true, Queue.unfinished(), () => true))
  await drain()
  assert.equal(old.folderId, undefined)
  assert.deepEqual(events, ['release first'])
})

test('upgrading or selecting a new default does not export completed history', async () => {
  const {Queue, Download, Delivery, Phase, drain, events, recoverDelivery} = state()
  const legacy = new Download()
  legacy.phase = Phase.Done
  const missing = new Download()
  missing.phase = Phase.Done
  missing.delivery = Delivery.Pending
  for (const row of [legacy, missing]) recoverDelivery(row, Queue.index.folders)
  Queue.index.items.push(legacy, missing)
  await Queue.changeFolder(false, [legacy, missing], () => true)
  await drain()
  assert.equal(legacy.delivery, undefined)
  assert.equal(missing.delivery, Delivery.Failed)
  assert.deepEqual(events, ['release first'])
})

test('new ordinary downloads publish once to the system folder without a custom grant', async () => {
  const {Queue, Delivery, Phase, task, drain, events, recoverDelivery} = state()
  Queue.index.folders = []
  Queue.options().downloadFolder = undefined
  const first = task(Phase.Done)
  const later = task(Phase.Running)
  assert.equal(first.systemFolder, true)
  recoverDelivery(first, [])
  assert.equal(first.delivery, Delivery.Pending)
  await drain()
  assert.equal(first.delivery, Delivery.Saved)
  assert.ok(await Queue.changeFolder(false, [], () => true))
  later.phase = Phase.Done
  await drain()
  const custom = task(Phase.Done)
  assert.ok(!custom.systemFolder)
  await drain()
  assert.deepEqual(events, ['commit system','commit system','commit next'])
  recoverDelivery(first, [])
  await drain()
  assert.equal(first.delivery, Delivery.Saved)
  assert.equal(events.length, 3)
})

test('an invalid custom grant never publishes to the system folder and failing reset restores prior intent', async () => {
  const {Queue, Download, Delivery, Phase, task, drain, events, recoverDelivery} = state()
  const legacy = Object.assign(new Download(), {phase: Phase.Paused})
  const custom = task(Phase.Paused)
  Queue.index.items.push(legacy)
  Queue.save = () => false
  await assert.rejects(Queue.changeFolder(true, [legacy, custom], () => true), /index/)
  assert.equal(legacy.delivery, undefined)
  assert.ok(!legacy.systemFolder)
  assert.equal(custom.folderId, 'first')
  assert.ok(!custom.systemFolder)
  custom.systemFolder = true
  custom.phase = Phase.Done
  recoverDelivery(custom, [])
  assert.equal(custom.delivery, Delivery.Failed)
  await drain()
  assert.deepEqual(events, [])
})

test('restoring the remaining custom assignments does not publish a legacy sandbox job', async () => {
  const {Queue, Download, Phase, task, drain, events} = state()
  const custom = task(Phase.Paused)
  const legacy = Object.assign(new Download(), {phase:Phase.Paused})
  Queue.index.items.push(legacy)
  await Queue.changeFolder(true, [], () => true)
  const source = read('TransferPanel.ets')
  const method = source.match(/^  private async changeFolder\([^]*?\n  }/m)[0]
  const Panel = new Function('Queue','touchFeedback','$r',
    stripTypeScriptTypes('class Panel {\n'+method+'\n}',{mode:'transform'})+'\nreturn Panel')(Queue,()=>{},x=>x)
  const dialogs = []
  const panel = Object.assign(new Panel(), {
    settings:true, activeTab:true, folderRevision:1, folderLabel:'', refresh(){},
    getUIContext() { return {getPromptAction:()=>({showDialog:async d=>{dialogs.push(d); return {index:1}}})} }
  })
  await panel.changeFolder(true)
  assert.match(dialogs[0].message, /1 个任务/)
  assert.ok(custom.systemFolder)
  assert.equal(legacy.delivery, undefined)
  legacy.phase = custom.phase = Phase.Done
  await drain()
  assert.deepEqual(events.slice().sort(), ['commit system','release first'])
})

test('first system download waits for the UI grant in background but never blocks selected folders', async () => {
  const {Queue, Phase, Delivery, task, events, drain, boundary} = state()
  Queue.foreground = false
  const picked = task(Phase.Done)
  Queue.options().downloadFolder = undefined
  const fresh = task(Phase.Done)
  Queue.index.items = [fresh, picked]
  await drain()
  assert.deepEqual(events, ['commit first','release first'])
  assert.equal(fresh.delivery, Delivery.Pending)
  Queue.setForeground(true)
  await new Promise(done=>setImmediate(done))
  assert.equal(fresh.delivery, Delivery.Saved)
  assert.deepEqual(events, ['commit first','release first','commit system'])
  boundary.systemReady = true
  Queue.setForeground(false)
  const follow = task(Phase.Done)
  await drain()
  assert.equal(follow.delivery, Delivery.Saved)
  assert.equal(events.filter(name=>name==='commit system').length, 2)
})

function systemPicker() {
  const events = []
  const ctx = {}
  const uri = 'file://docs/storage/Users/currentUser/Download/com.asterlink.app'
  let result = [uri + '/']
  let valid = true
  const picker = {
    DocumentSaveOptions: class {},
    DocumentPickerMode: {DOWNLOAD:1},
    DocumentViewPicker: class {
      constructor(context) { assert.equal(context, ctx) }
      async save(options) {
        events.push(options.pickerMode)
        assert.deepEqual(Object.keys(options), ['pickerMode'])
        return result
      }
    }
  }
  const fileShare = {
    OperationMode: {READ_MODE:1, WRITE_MODE:2},
    async checkPersistentPermission() { return [true] },
    async deactivatePermission() { events.push('deactivate') },
    async revokePermission() { events.push('revoke') }
  }
  const open = async (context, address) => {
    assert.equal(context, ctx)
    assert.equal(address, uri)
    return { async check() { if (!valid) throw new Error('changed') } }
  }
  const Klass = new Function('picker','fileShare','openFolder','checkFolderUri','canIUse',
    stripTypeScriptTypes(read('DownloadDestination.ets'), {mode:'transform'}) + '\nreturn DownloadDestination')(
      picker, fileShare, open, () => {}, () => true)
  return {Klass, events, ctx, uri, changed: v => { valid = !v }, give: rows => { result = rows }}
}

test('system picker requests once and releasing a manual assignment cannot revoke the same system grant', async () => {
  const {Klass, ctx, events, uri} = systemPicker()
  const first = Klass.prepareSystem(ctx)
  const other = Klass.prepareSystem(ctx)
  await Klass.release({id:'explicit',uri}, [])
  assert.equal(await first, await other)
  assert.equal(Klass.systemReady, true)
  await Klass.release({id:'encoded',uri:uri.replace('asterlink','%61sterlink')}, [])
  assert.deepEqual(events, [1])
  await Klass.release({id:'custom',uri:uri+'-manual'}, [])
  assert.deepEqual(events, [1,'deactivate','revoke'])
})

test('ambiguous system grants and replaced destinations fail closed and allow fresh later grants', async () => {
  const {Klass, ctx, events, uri, changed, give} = systemPicker()
  for (const response of [[],[uri,uri]]) {
    give(response)
    await assert.rejects(Klass.prepareSystem(ctx), /folder/)
    assert.equal(Klass.systemReady, false)
  }
  give([uri])
  const grant = await Klass.prepareSystem(ctx)
  changed(true)
  await assert.rejects(Klass.prepareSystem(ctx), /folder/)
  assert.equal(Klass.systemReady, false)
  changed(false)
  assert.notEqual(await Klass.prepareSystem(ctx), grant)
  assert.deepEqual(events,[1,1,1,1])
})

test('empty folders use only the original active destination and stop on selection or account changes', async()=>{
  const {Queue,boundary}=state()
  const paths=[['books','notes']]
  let selected=true, touched=0
  boundary.saveEmptyFolders=async (_ctx,target,rows,current)=>{
    assert.equal(current(),true)
    assert.equal(target.id,'first')
    assert.deepEqual(rows,paths)
    selected=false
    assert.equal(current(),false)
    touched++
  }
  await Queue.saveEmptyFolders(paths,()=>selected,undefined,'first')
  selected=true
  await assert.rejects(Queue.saveEmptyFolders(paths,()=>true,'missing'))
  await assert.rejects(Queue.saveEmptyFolders(paths,()=>true,undefined,'other'))
  await assert.rejects(Queue.saveEmptyFolders(paths,()=>false,undefined,'first'))
  assert.equal(touched,1)
})
