import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = name => readFileSync(new URL('../entry/src/main/ets/transfers/' + name, import.meta.url), 'utf8')
const size = source('TransferModel.ts').match(/function displaySize\([\s\S]*?\n\}/)[0]
const logic = source('UploadList.ets').replace(/^import .+$/gm, '')
  .replace(/^  (?:@Styles\r?\n  cardStyle\(\)|@Builder\r?\n  private \w+\([^\n]*\)|build\(\)) \{[\s\S]*?^  \}\r?$/gm, '')
  .replace(/@Component\s+(?:export )?struct /g, 'class ')
  .replace(/@(Prop|State)\s+(?:@Watch\('sync'\)\s+)?/g, '')
const load = new Function('UploadQueue', 'AccountStore', 'touchFeedback', '$r',
  stripTypeScriptTypes(size + '\n' + logic, { mode: 'transform' }) +
  '\nreturn { UploadList, uploadSpeed, uploadFolder, resumable, detailKey, byteProgress, detailCounts, DETAIL_STATUS }')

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
    checkReceipt: async id => { events.push(['check', id]) },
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

test('the receipt control is separate from start and ignores stale, busy and already confirmed tasks', () => {
  const pending = row('one', {copying:true, retryable:false, uncertain:true, checkable:true})
  const {list, update, events, switchAccount} = panel([pending])
  const view = list.rows[0]
  list.control(view, false)
  list.checkReceipt(view)
  for (const change of [{active:true}, {uncertain:false}, {checkable:false}, {finished:true}, {copying:false}]) {
    update([{...pending, ...change}])
    list.checkReceipt(view)
  }
  update([pending])
  switchAccount()
  list.checkReceipt(view)
  assert.deepEqual(events, [['check','one']])
})

test('only a current, idle journal receipt can be acknowledged in the removal dialog', () => {
  const pending = row('original', {copying:true, retryable:false, uncertain:true, acknowledge:true})
  const {list, queue, events, update, switchAccount} = panel([pending])
  let dialog
  list.getUIContext = () => ({showAlertDialog(data) {dialog = data}})
  queue.remove = (id, acknowledge) => events.push([id, acknowledge])
  for (const change of [{acknowledge:false}, {active:true}, {uncertain:false}, {finished:true}]) {
    list.remove(list.rows[0])
    update([{...pending, ...change}])
    dialog.secondaryButton.action()
    update([pending])
  }
  list.remove(list.rows[0])
  switchAccount()
  dialog.secondaryButton.action()
  assert.deepEqual(events, [])
  update([pending])
  list.remove(list.rows[0])
  assert.match(dialog.message, /同名/)
  assert.match(dialog.secondaryButton.value, /已核对/)
  dialog.secondaryButton.action()
  assert.deepEqual(events, [['original', true]])
})

test('only explicit re-selection can resume a local file after a restart', async () => {
  const reselect = row('local', {copying:false, reselect:true})
  const {list,queue,events,update} = panel([reselect,row('normal')],3)
  queue.resumeAll=async ids=>events.push(['all',...ids])
  const original = list.rows[0]
  await list.resumeAll()
  list.control(original,false)
  update([{...reselect, reselect:false}])
  list.control(original,false)
  assert.deepEqual(events,[['all','normal'],['start','local']])
})

const folder = row('batch', {copying:true, folder:true, active:true, retryable:false, detailCount:39})
const report = (total, items=[]) => ({total, items, rapid:3, uploaded:2, skipped:1, failed:1, uncertain:1})

test('the live detail sheet requests only 12 outcomes, clamps shrinking pages and never starts a job', () => {
  const {list,queue,events,update,DETAIL_STATUS} = panel([folder],1)
  const calls = []
  let count = 27
  queue.details = (...args) => {calls.push(args); return report(count)}
  update([folder])
  assert.equal(calls.length, 0)
  const view = list.rows[0]
  list.inspect(view)
  assert.deepEqual(calls[0], [folder.id,0,12,''])
  const running = DETAIL_STATUS.indexOf('running')
  list.loadResults(view,running,2)
  assert.equal(list.resultPage, 2)
  count = 12
  update([folder])
  assert.deepEqual(calls.slice(-2), [[folder.id,24,12,'running'],[folder.id,0,12,'running']])
  assert.equal(list.resultPage, 0)
  assert.equal(list.resultFilter, running)
  count = 0
  update([{...folder, active:false, finished:true}])
  assert.equal(list.rows.length, 0)
  assert.equal(list.results.total, 0)
  assert.equal(list.inspecting, true)
  list.loadResults(view, -1, 0)
  list.loadResults(view, 0, -1)
  assert.deepEqual(calls.at(-1), [folder.id,0,12,'running'])
  assert.deepEqual(events, [])
})

test('a sheet opened during scanning can still filter the same task when the report arrives', () => {
  const {list,queue,update,DETAIL_STATUS} = panel([{...folder,detailCount:undefined}])
  const initial = list.rows[0]
  const calls = []
  queue.details = (...args) => {calls.push(args); return report(39)}
  list.inspect(initial)
  assert.equal(calls.length, 0)
  update([folder])
  assert.equal(list.results.total, 39)
  list.loadResults(initial,DETAIL_STATUS.indexOf('success'),1)
  assert.deepEqual(calls.at(-1), [folder.id,12,12,'success'])
  assert.equal(list.resultPage, 1)
})

test('stale controls and callbacks cannot show another account or task after removal, dismissal, or a filter change', () => {
  for (const end of ['switch','remove','dismiss','filter','disappear','lost','inactive']) {
    const {list,queue,update,switchAccount,events} = panel([folder])
    let calls = 0
    queue.details = () => {calls++; return report(39)}
    const view = list.rows[0]
    list.inspect(view)
    list.loadResults(view, 2, 1)
    if (end === 'switch') switchAccount()
    if (end === 'remove') update([])
    if (end === 'dismiss') {list.inspecting=false; list.dismissed()}
    if (end === 'filter') {list.filter=3; list.sync()}
    if (end === 'disappear') list.aboutToDisappear()
    if (end === 'lost') update([{...folder,detailCount:undefined}])
    if (end === 'inactive') list.active=false
    list.loadResults(view, 1, 1)
    assert.equal(list.results, undefined, end)
    assert.equal(list.resultPage, 0)
    assert.equal(list.resultFilter, 0)
    assert.equal(calls, 2)
    assert.deepEqual(events, [])
  }
})

test('only folder results are queried and the refresh key reflects every visible transfer change', () => {
  const {list,queue,update,detailKey,byteProgress,detailCounts} = panel([{...folder,folder:false}])
  queue.details = () => assert.fail('ordinary uploads have no outcome query')
  list.inspect(list.rows[0])
  assert.equal(list.results, undefined)
  update([{...folder,copying:false}])
  assert.equal(list.results, undefined)
  const detail = {index:0, status:'running', phase:'正在下载', done:1, total:10, error:''}
  assert.ok(byteProgress(detail))
  assert.ok(byteProgress({...detail, phase:'正在上传'}))
  assert.ok(!byteProgress({...detail, phase:'正在秒传'}))
  assert.ok(!byteProgress({...detail, status:'success'}))
  for (const change of [{index:1}, {phase:'正在上传'}, {status:'failed'}, {done:2}, {total:20}, {error:'读取失败'}]) {
    assert.notEqual(detailKey(detail), detailKey({...detail,...change}))
  }
  assert.equal(detailCounts(report(0)), '秒传 3  中转 2  同名跳过 1  失败 1  未确认 1')
})

test('switching identities during a result read discards both the stale page and its summary', () => {
  const {list,queue,switchAccount} = panel([folder])
  queue.details = () => {switchAccount(); return report(39)}
  list.inspect(list.rows[0])
  assert.equal(list.inspecting, false)
  assert.equal(list.detail, undefined)
  assert.equal(list.results, undefined)
})
