// Node 24, synthetic queue state. No accounts, network, files or device UI.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const read = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const panel = read('transfers/TransferPanel.ets')
const methods = (start, end) => {
  const i = panel.indexOf(start), j = panel.indexOf(end, i)
  assert.ok(i >= 0 && j > i)
  return panel.slice(i, j)
}
const source = [
  read('core/Providers.ts'), read('transfers/TransferModel.ts'), read('transfers/Queue.ets'),
  panel.slice(0, panel.indexOf('@Component')),
  'class Edit {', methods('aboutToAppear()', 'build()'), '}',
  'class Panel {', methods('private refresh()', 'private groupDownloads()'),
  methods('private update(', 'private exportable('), methods('private profileId()', 'private laneName('), '}'
].join('\n')
const load = new Function('fs', 'AccountStore', 'UploadQueue', stripTypeScriptTypes(source, {mode:'transform'}) +
  '\nreturn {Queue, Download, Edit, Panel, Phase, transferFacts, connectionProfiles, settingNumber, limitsFor}')

function fixture(saved) {
  const changes = []
  const app = load({accessSync: () => true, readTextSync: () => saved}, {onRevoked() {}},
    {setConcurrency(n) { changes.push(n) }})
  const {Queue, Panel} = app
  Queue.initialized = !saved
  Queue.tick = async () => {}
  Queue.schedule = () => {}
  Queue.save = () => { saved = JSON.stringify(Queue.index) }
  const view = Object.assign(new Panel(), {groupDownloads() {}, profile: 0, profiles: app.connectionProfiles()})
  view.refresh()
  return {...app, view, changes, snapshot: () => saved}
}

test('upload and cross-drive copy share one persisted cap, separate from ordinary downloads', async () => {
  const app = fixture()
  assert.equal(app.view.crossConcurrent, 3)
  app.view.updateUploads(8)
  assert.deepEqual(app.changes, [8])
  app.view.update(31, true, 16, false, 1)
  const saved = fixture(app.snapshot())
  await saved.Queue.init({filesDir: '/virtual'})
  saved.view.refresh()
  assert.equal(saved.view.crossConcurrent, 8)
  assert.equal(saved.view.concurrent, 31)
  saved.view.updateUploads(1)
  assert.deepEqual(saved.changes, [1])
  for (const bad of [9, 0, 1.5, '8', undefined]) {
    const prev = fixture(JSON.stringify({items: [], options: {concurrency: 2, crossTransferConcurrent: bad}}))
    await prev.Queue.init({filesDir: '/virtual'})
    prev.view.refresh()
    assert.equal(prev.view.crossConcurrent, 3)
    assert.equal(prev.view.concurrent, 2)
  }
})

test('settings preserve separate global, Quark direct and Quark fast limits across relaunch', async () => {
  const {view, Queue, limitsFor, snapshot} = fixture()
  assert.deepEqual([view.quarkFast, view.quarkGuest, view.ucGuest, view.temporaryShares],
    [true, false, true, true])
  assert.deepEqual([view.concurrent, view.limit, view.retries], [3, 0, 64])
  assert.equal(new Set(view.profiles.map(p => p.id)).size, view.profiles.length)
  for (const [key, count] of [['', 32], ['quark', 128], ['quark_fast', 64]]) {
    view.profile = view.profiles.findIndex(p => p.id === key)
    assert.ok(view.profile >= 0)
    assert.ok(limitsFor(view.profileId()).includes(count))
    Queue.setConnections(view.profileId(), count)
    view.refresh()
    assert.equal(view.lanes, count)
  }
  view.sources(false, true, false, false)
  view.update(32, true, 10000000, true, 0)
  const restored = fixture(snapshot())
  await restored.Queue.init({filesDir: '/virtual'})
  restored.view.refresh()
  const {quarkFast, quarkGuest, ucGuest, temporaryShares, concurrent, wifi, limit, parallel, retries} = restored.view
  assert.deepEqual([quarkFast, quarkGuest, ucGuest, temporaryShares], [false, true, false, false])
  assert.deepEqual([concurrent, wifi, limit, parallel, retries], [32, true, 10000000, true, 0])
  const settings = restored.Queue.options()
  assert.deepEqual(settings.byDrive, {quark:128, quark_fast:64})
  assert.equal(settings.driveConnections, 32)
  restored.Queue.setConnections('quark_fast', -1)
  assert.deepEqual(settings.byDrive, {quark:128})
  assert.equal(restored.Queue.connectionSetting('quark_fast'), -1)
})

test('input bounds reject unsupported rates and editing survives a refresh without duplicate saves', () => {
  const {Edit, settingNumber} = fixture()
  for (const text of ['', '-1', '0.5', '1', '15', '10000001', '1e5', '0x10', '1 024']) {
    assert.equal(settingNumber(text, 16, 10000000, true), -1)
  }
  for (const n of [0, 16, 257, 10000000]) assert.equal(settingNumber(String(n), 16, 10000000, true), n)
  assert.equal(settingNumber('0', 1, 32, false), -1)
  assert.equal(settingNumber('33', 1, 32, false), -1)
  assert.equal(settingNumber('65', 0, 64, false), -1)
  const saved = [], errors = []
  const field = Object.assign(new Edit(), {
    min: 0, max: 64, value: 64, allowZero: false, change: n => saved.push(n),
    getUIContext: () => ({getPromptAction: () => ({showToast: data => errors.push(data)})})
  })
  field.aboutToAppear()
  field.draft = '0'
  field.pending = true
  field.resetDraft()
  field.applyValue()
  field.applyValue()
  assert.deepEqual(saved, [0])
  field.value = 0
  field.draft = '65'
  field.pending = true
  field.applyValue()
  assert.equal(field.draft, '0')
  assert.equal(errors.length, 1)
  assert.deepEqual(saved, [0])
})

test('long-press details track the right task, distinguish body and request peaks and never echo raw fields', () => {
  const {Download, Phase, view, Queue} = fixture()
  const secret = 'https://fixture.example/secret?account=user'
  const row = Object.assign(new Download(), {
    platform: 'quark', tid: 'unique', owner: secret, name: secret, detail: secret, file: secret,
    temporary: secret, fast: true, transport: 'stream', phase: Phase.Running, rate: 786432,
    peakLanes: 64, usedLanes: 7, timedRanges: 75, tlsRanges: 33, httpVersion: '1.1', httpStatus: 206
  })
  Queue.index.items.push(row, Object.assign(new Download(), {tid: 'other', peakLanes: 500}))
  view.inspect(row)
  const facts = () => Object.fromEntries(view.facts.map(f => [f.title, f.value]))
  const info = facts()
  assert.equal(info['本次请求并发峰值'], '64 路')
  assert.equal(info['本次接收并发峰值'], '7 路')
  assert.equal(info['有 TLS 握手耗时的分片'], '33 / 75')
  assert.equal(info['探测协议'], 'HTTP/1.1')
  assert.equal(info['探测状态码'], '206')
  assert.equal(info['下载方式'], '夸克快传')
  assert.equal(info['临时转存'], '是')
  assert.ok(!JSON.stringify(info).includes('secret'))
  Object.assign(row, {usedLanes: 0, rangeReason: 'no-validator', fast: false, temporary: ''})
  view.refresh()
  assert.equal(facts()['本次接收并发峰值'], '暂无数据')
  assert.equal(facts()['分片状态'], '缺少可靠的文件版本标识')
  assert.equal(facts()['下载方式'], '夸克直链')
  assert.equal(facts()['临时转存'], '否')
  Object.assign(row, {rangeReason: secret, httpVersion: secret, httpStatus: secret, transport: secret,
    peakLanes: secret, timedRanges: secret, retries: secret, platform: secret, rate: secret})
  view.refresh()
  assert.ok(!JSON.stringify(facts()).includes('secret'))
  Queue.index.items.shift()
  view.refresh()
  assert.equal(view.inspecting, false)
})

test('details round remaining bytes up using the live rate and suppress stale completion estimates',()=>{
  const {Download,Phase,transferFacts}=fixture()
  const estimate=(bytes,extra={})=>transferFacts(Object.assign(new Download(),{
    phase:Phase.Running,total:bytes+1234,received:1234,rate:10
  },extra)).find(row=>row.title==='预计剩余')?.value
  assert.equal(estimate(1),'1 秒')
  assert.equal(estimate(590),'59 秒')
  assert.equal(estimate(591),'1 分钟')
  assert.equal(estimate(601),'2 分钟')
  assert.equal(estimate(35401),'1 小时')
  assert.equal(estimate(36001),'1 小时 1 分钟')
  assert.equal(estimate(25*36000),'1 天 1 小时')
  for(const extra of [{phase:Phase.Done},{phase:Phase.Paused},{total:0},{rate:0},{rate:Infinity},
    {received:-1},{total:NaN},{publishing:true},{total:1234},{total:1233}]){
    assert.equal(estimate(1000,extra),undefined)
  }
})
