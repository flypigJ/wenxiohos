import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
const size = source('TransferModel.ts').match(/function displaySize\([\s\S]*?\n\}/)[0]
const logic = source('UploadList.ets').replace(/^import .+$/gm, '')
  .replace(/^  (?:@Builder\r?\n  private \w+\([^\n]*\)|build\(\)) \{[\s\S]*?^  \}\r?$/gm, '')
  .replace(/@Component\s+(?:export )?struct /g, 'class ')
  .replace(/@(Prop|State)\s+(?:@Watch\('sync'\)\s+)?/g, '')
const load = new Function('UploadQueue', 'AccountStore', 'touchFeedback', '$r',
  stripTypeScriptTypes(size + '\n' + logic, { mode: 'transform' }) +
  '\nreturn { UploadList, uploadSpeed, uploadFolder, resumable }')

const row = (id, extra = {}) => ({ id, name: '名称' + id, platform: 'quark', ownerId: 'a',
  active: false, finished: false, retryable: true, uncertain: false, ...extra })

function panel(items, filter = 0) {
  const events = []
  let generation = 0
  let changed
  let dialog
  const queue = {
    rows: () => items,
    watch(fn) { changed = fn; fn(items); return () => { changed = undefined } },
    location: () => undefined,
    start: id => events.push(['start', id]),
    pause: id => events.push(['pause', id]),
    remove: id => events.push(['remove', id])
  }
  const store = { watching() { const version = generation; return () => version === generation } }
  const api = load(queue, store, () => {}, () => '')
  const list = new api.UploadList()
  list.active = true
  list.filter = filter
  list.getUIContext = () => ({ showAlertDialog(data) { dialog = data } })
  list.onCopy = async value => { events.push(['copy', value]); return true }
  list.onOpen = (platform, id) => events.push(['open', platform, id])
  list.aboutToAppear()
  return { ...api, list, queue, events, switchAccount() { generation++ },
    confirm() { dialog.secondaryButton.action() },
    update(next) { items = next; changed?.(items) } }
}

test('upload sections separate active, completed, retryable and uncertain tasks', () => {
  const active = row('a', { active: true, retryable: false })
  const done = row('b', { finished: true, retryable: false })
  const paused = row('c')
  const uncertain = row('d', { uncertain: true, retryable: false })
  const stopped = row('e', { retryable: false })
  const { list } = panel([active, done, paused, uncertain, stopped])
  for (const [filter, ids] of [[0, 'abcde'], [1, 'a'], [2, 'b'], [3, 'cd']]) {
    list.filter = filter
    list.sync()
    assert.equal(list.rows.map(view => view.item.id).join(''), ids)
  }
})

test('upload cards show only active, measured and finite stream rates', () => {
  const { uploadSpeed } = panel([])
  const active = row('a', { active: true, uploadRate: 1024, downloadRate: 2048 })
  assert.equal(uploadSpeed(active), '上行 1.0 KB/s  下行 2.0 KB/s')
  assert.equal(uploadSpeed({ ...active, uploadRate: 0 }), '下行 2.0 KB/s')
  assert.equal(uploadSpeed({ ...active, downloadRate: Number.NaN }), '上行 1.0 KB/s')
  assert.equal(uploadSpeed({ ...active, active: false }), '')
  assert.equal(uploadSpeed({ ...active, uploadRate: -1, downloadRate: Infinity }), '')
  assert.equal(uploadSpeed(row('b', { active: true })), '')
})

test('continue all submits one snapshot, ignores unconfirmed writes and stops on account or page changes', async () => {
  const waiting = row('a')
  const blocked = row('b', { uncertain: true })
  const other = row('c', { copying: true })
  const { list, queue, update, switchAccount, resumable } = panel([waiting, blocked, other], 3)
  let pending
  let current
  const batches = []
  queue.resumeAll = (ids, valid) => {
    batches.push(ids)
    current = valid
    return new Promise(resolve => { pending = resolve })
  }
  assert.equal(resumable(blocked), false)
  const first = list.resumeAll()
  await list.resumeAll()
  update([blocked, other, row('d')])
  assert.deepEqual(batches, [['a', 'c']])
  assert.equal(current(), true)
  switchAccount()
  assert.equal(current(), false)
  pending()
  await first
  await list.resumeAll()
  assert.equal(batches.length, 1)
  update([blocked, other])
  const second = list.resumeAll()
  assert.equal(current(), true)
  list.aboutToDisappear()
  assert.equal(current(), false)
  pending()
  await second
  assert.deepEqual(batches, [['a', 'c'], ['c']])
})

test('live details follow a task leaving the filter, reveal only names and recheck navigation on tap', async () => {
  const task = row('a', { active: true, retryable: false })
  const { list, queue, events, update, uploadFolder } = panel([task], 1)
  const view = list.rows[0]
  assert.equal(uploadFolder(view), '')
  queue.location = () => ({ platform: task.platform, owner: 'a', workspace: 'hidden', path: [] })
  assert.equal(uploadFolder(view), '全部文件')
  queue.location = () => ({ platform: task.platform, owner: 'a', workspace: 'hidden',
    path: [{ id: 'opaque', name: '资料' }, { id: 'private', name: '照片' }] })
  assert.equal(uploadFolder(view), '资料 / 照片')
  list.inspect(view)
  update([{ ...task, active: false, finished: true, done: 400 }])
  assert.equal(list.rows.length, 0)
  assert.equal(list.detail.item.done, 400)
  await list.copyName(view)
  queue.location = () => undefined
  list.openFolder(view)
  assert.deepEqual(events, [['copy', task.name]])
  queue.location = () => ({ platform: task.platform, owner: 'a', path: [] })
  list.openFolder(view)
  list.dismissed()
  assert.deepEqual(events, [['copy', task.name], ['open', task.platform, task.id]])
  assert.equal(list.inspecting, false)
})

test('folder access is checked against the task and original session again when the sheet closes', () => {
  const task = row('a')
  const { list, queue, events, switchAccount, uploadFolder } = panel([task])
  const view = list.rows[0]
  const target = { platform: task.platform, owner: 'a', path: [] }
  queue.location = () => ({ ...target, owner: 'b' })
  assert.equal(uploadFolder(view), '')
  queue.location = () => ({ ...target, platform: 'uc' })
  assert.equal(uploadFolder(view), '')
  queue.location = () => target
  list.inspect(view)
  list.openFolder(view)
  assert.deepEqual(events, [])
  switchAccount()
  assert.equal(uploadFolder(view), '')
  list.dismissed()
  assert.deepEqual(events, [])
})

test('resume rechecks visible rows before enqueueing and never admits unseen or unconfirmed tasks', async () => {
  const task = row('a')
  const other = row('b')
  const { list, queue, events } = panel([task, other], 3)
  queue.resumeAll = async ids => { events.push(ids) }
  queue.rows = () => [{ ...task, uncertain: true }, row('c')]
  list.control(list.rows[0], false)
  await list.resumeAll()
  assert.deepEqual(events, [])
  queue.rows = () => [other, row('c')]
  await list.resumeAll()
  assert.deepEqual(events, [['b']])
})

test('stale menu, controls and removal confirmation cannot act on a changed or deleted task', async () => {
  const task = row('a')
  const { list, queue, events, update, confirm, switchAccount } = panel([task])
  queue.location = () => ({ platform: task.platform, owner: task.ownerId, path: [] })
  const stale = list.rows[0]
  list.remove(stale)
  switchAccount()
  confirm()
  await list.copyName(stale)
  list.openFolder(stale)
  list.control(stale, false)
  update([task])
  const restored = list.rows[0]
  list.control(restored, false)
  update([{ ...task, active: true, retryable: false }])
  list.control(restored, false)
  list.control(restored, true)
  list.remove(restored)
  list.inspect(restored)
  update([])
  assert.equal(list.inspecting, false)
  update([task])
  confirm()
  await list.copyName(restored)
  list.openFolder(restored)
  list.control(restored, false)
  assert.deepEqual(events, [['start', 'a'], ['pause', 'a']])
})
