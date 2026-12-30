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
      events.push('commit ' + token.id)
    }
  }
  const app = load(boundary)
  const {Queue, Download, assignFolder} = app
  Queue.initialized = true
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
  assert.equal(retry.delivery, undefined)
  assert.equal(later.delivery, undefined)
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
