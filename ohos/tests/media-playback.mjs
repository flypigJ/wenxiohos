// Exercise the actual controller methods with offline AVPlayer callbacks.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { BoostControl, FIXED_RATES, RateQueue, orderedEpisodes, preferredRate, resumeAt }
  from '../entry/src/main/ets/media/PlaybackModel.ts'

const source = file => readFileSync(new URL('../entry/src/main/ets/media/' + file, import.meta.url), 'utf8')
const panel = source('MediaPanel.ets').split('  @Builder')[0]
  .replace(/^import [^']*'[^']*'\s*$/gm, '').replace(/^export \{ MediaItem \}/m, '')
  .replace(/@Component\s+export struct /, 'class ').replace(/@(Prop|State) /g, '') + '\n}'
const model = source('PlaybackModel.ts').replace(/^export /gm, '')
const privateSource = source('OnlineReader.ets').split('export function previewError')[0]
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const clock = source('MediaFormat.ts').replace(/^export /gm, '')
const build = new Function('deviceInfo', 'media', 'TouchType', 'Scroller', 'XComponentController', 'touchFeedback',
  'online', stripTypeScriptTypes([model, privateSource, clock, panel].join('\n'), { mode: 'transform' }) + '\nreturn MediaPanel')

function setup(version = 26) {
  const speeds = [], saved = new Map(), actions = [], loads = []
  const PlaybackSpeed = Object.fromEntries(FIXED_RATES.map((value, i) =>
    ['SPEED_FORWARD_' + value.toFixed(2).replace('.', '_') + '_X', i]))
  const Panel = build({ sdkApiVersion: version }, { PlaybackSpeed }, { Down: 0, Move: 1, Up: 2, Cancel: 3 },
    class {}, class {}, () => {}, url => /^https?:/.test(url))
  const p = new Panel()
  p.player = {
    state: 'playing', setPlaybackRate: value => speeds.push(value), setSpeed: i => speeds.push(FIXED_RATES[i]),
    async play() { actions.push('play') }, async pause() { actions.push('pause') },
    async release() { actions.push('release') }, seek(ms) { actions.push(ms) }
  }
  p.prefs = { putSync: (key, value) => saved.set(key, value), getSync: (key, def) => saved.get(key) ?? def,
    async flush() {} }
  p.load = (url, title) => { loads.push(url); p.currentUrl = url; p.currentTitle = title }
  p.onClose = () => actions.push('close')
  p.ready = p.playing = true
  p.duration = 120000
  p.currentUrl = p.url = 'file://sandbox/private-path'
  p.currentTitle = p.title = 'local.mp4'
  const touch = (type, x, y) => p.screenTouch({ type, touches: x === undefined ? [] : [{windowX:x, windowY:y}] })
  const dispose = () => p.release()
  return { p, speeds, saved, actions, loads, touch, dispose }
}

test('long hold starts at 2x, ignores jitter, moves in half steps and reverses immediately at a limit', () => {
  const b = new BoostControl()
  b.begin(100, 100, 2, true)
  assert.equal(b.rate, 2)
  assert.equal(b.move(123, 108), '')
  assert.equal(b.move(148, 112), 'rate')
  assert.equal(b.rate, 3)
  assert.deepEqual(b.visibleSteps(), [2, 2.5, 3, 3.5, 4])
  assert.equal(b.move(500, 114), 'rate')
  assert.equal(b.rate, 4)
  assert.equal(b.move(477, 114), '')
  assert.equal(b.move(476, 114), 'rate')
  assert.equal(b.rate, 3.5)
  assert.equal(b.move(50, 114), 'rate')
  assert.equal(b.rate, 1.25)
  assert.equal(b.move(74, 114), 'rate')
  assert.equal(b.rate, 1.5)
  b.release(false)
  assert.equal(b.rate, 0)
})

test('vertical turn can lock after changing speed, release and unrelated cancelled taps retain the lock', () => {
  const b = new BoostControl()
  b.begin(100, 110, 2, true)
  b.move(148, 129)
  assert.equal(b.move(150, 82), '')
  assert.equal(b.move(151, 81), 'lock')
  b.release(false)
  b.release(true)
  assert.equal(b.locked, true)
  assert.equal(b.rate, 3)
  b.begin(20, 90, 2, true)
  assert.equal(b.rate, 3)
  assert.equal(b.move(20, 138), 'cancel')
  assert.equal(b.locked, false)
  assert.equal(b.rate, 0)
  assert.equal(b.move(60, 138), '')
})

test('native rate acknowledgements coalesce rapid updates, including release before callback', () => {
  const q = new RateQueue()
  assert.equal(q.request(2), 2)
  assert.equal(q.request(2.5), 0)
  assert.equal(q.request(3), 0)
  assert.equal(q.request(1.5), 0)
  assert.equal(q.acknowledge(3), 0)
  assert.equal(q.acknowledge(2), 1.5)
  assert.equal(q.acknowledge(2), 0)
  assert.equal(q.acknowledge(1.5), 0)
  assert.equal(q.applied, 1.5)
  assert.equal(preferredRate(4, 3, false), 1.25)
  assert.equal(preferredRate(4, 3, true), 4)
  assert.equal(preferredRate(0, 2, true), 1)
})

test('controller restores 1.5x on slide-down, regular release and multi-touch cancellation', async () => {
  for (const end of ['cancel', 'up', 'pinch', 'pause', 'background']) {
    const {p, touch, speeds, dispose} = setup()
    try {
      p.speed = 1.5
      p.updateRate()
      p.acknowledgeRate(0, 1.5)
      touch(0, 40, 100)
      p.beginHold()
      touch(1, 88, 100)
      p.acknowledgeRate(0, 2)
      assert.equal(p.activeRate, 3)
      if (end === 'cancel') touch(1, 89, 150)
      if (end === 'up') touch(2)
      if (end === 'pinch') p.screenTouch({type:1, touches:[{}, {}]})
      if (end === 'pause') p.toggle()
      if (end === 'background') { p.foreground = false; p.pauseHidden() }
      p.acknowledgeRate(0, 3)
      assert.deepEqual(speeds, [1.5, 2, 3, 1.5])
      assert.equal(p.activeRate, 1.5)
      assert.equal(p.locked, false)
      assert.equal(p.scrubbing, false)
    } finally { await dispose() }
  }
})

test('legacy devices only submit available fixed speed values, and seeking never starts a boost', async () => {
  const {p, touch, speeds, dispose} = setup(18)
  try {
    p.scrubbing = true
    touch(0, 0, 100)
    p.beginHold()
    assert.deepEqual(speeds, [])
    p.scrubbing = false
    p.beginHold()
    touch(1, 50, 100)
    p.acknowledgeRate(0, 2)
    assert.deepEqual(speeds, [2, 3])
    touch(1, 50, 50)
    touch(2)
    assert.equal(p.locked, true)
    touch(0, 0, 0)
    touch(3)
    assert.equal(p.locked, true)
  } finally { await dispose() }
})

test('resume excludes the opening seconds and the final two percent bounded by 5 and 30s', () => {
  assert.equal(resumeAt(4999, 120000), 0)
  assert.equal(resumeAt(5000, 120000), 5000)
  assert.equal(resumeAt(114000, 120000), 114000)
  assert.equal(resumeAt(115000, 120000), 0)
  assert.equal(resumeAt(980000, 1000000), 0)
  assert.equal(resumeAt(3569000, 3600000), 3569000)
  assert.equal(resumeAt(3570000, 3600000), 0)
  assert.equal(resumeAt(9999, 0), 0)
})

test('completion during a lock restores the base speed, and API 23+ verifies a missing callback', async () => {
  const { p, speeds, touch, dispose } = setup()
  try {
    touch(0, 80, 120)
    p.beginHold()
    touch(1, 80, 72)
    touch(2)
    p.player.getPlaybackRate = async () => 2
    await p.verifyRate(0, 2)
    assert.equal(p.rates.applied, 2)
    assert.equal(p.locked, true)
    p.player.state = 'completed'
    await p.onState(p.player, 'completed', 0)
    assert.equal(p.locked, false)
    assert.deepEqual(speeds, [2, 1])
    assert.equal(p.activeRate, 1)
    p.acknowledgeRate(0, 1)
    p.acknowledgeRate(0, 2)
    assert.equal(p.rates.applied, 1)
  } finally { await dispose() }
})

test('rejected speed uses the measured native rate, and late callbacks from the previous file are ignored', async () => {
  const { p, touch, dispose } = setup()
  const notices = []
  p.tip = message => notices.push(message)
  try {
    touch(0, 80, 120)
    p.beginHold()
    p.player.getPlaybackRate = async () => 1
    await p.verifyRate(0, 2)
    assert.equal(p.activeRate, 1)
    assert.equal(p.boost.active, false)
    assert.equal(notices.length, 1)
    p.generation++
    p.speed = 2
    p.updateRate()
    p.acknowledgeRate(0, 2)
    assert.equal(p.rates.waitingFor(2), true)
    p.acknowledgeRate(1, 2)
    assert.equal(p.rates.applied, 2)
  } finally { await dispose() }
})

test('playlist search does not alter natural episode order or change stable ties', async () => {
  const names = ['第十一集', '第2集', '第02集', '第一集', '第100集']
  assert.deepEqual(orderedEpisodes(names, 0), [0, 1, 2, 3, 4])
  assert.deepEqual(orderedEpisodes(names, 1), [3, 1, 2, 0, 4])
  assert.deepEqual(orderedEpisodes(names, 2), [4, 0, 1, 2, 3])
  const { p, loads, dispose } = setup()
  p.playlist = names.map((title, index) => ({ title, url:'file://local/' + index }))
  p.currentIndex = 0
  p.reorder(1)
  p.searchEpisodes('十一')
  assert.deepEqual(p.episodeRows, [0])
  assert.equal(p.adjacent(-1), 2)
  p.stepEpisode(1)
  assert.deepEqual(loads, ['file://local/4'])
  p.chooseEpisode(4)
  assert.equal(loads.length, 1)
  await dispose()
})

test('automatic next is opt-in for this session, never opens signed/authenticated items', async () => {
  for (const mode of ['manual', 'auto', 'signed', 'cloud', 'headers']) {
    const { p, loads, dispose } = setup()
    p.playlist = [{ title:'one', url:p.currentUrl }, { title:'two',
      url: mode === 'signed' ? 'https://test.example/v?signature=example' : 'file://local/2' }]
    p.currentIndex = 0
    p.reorder(0)
    if (mode !== 'manual') p.autoNext = true
    if (mode === 'cloud') p.cloud = true
    if (mode === 'headers') p.headers = { Authorization: 'fixture' }
    p.finish()
    assert.deepEqual(loads, mode === 'auto' ? ['file://local/2'] : [])
    await dispose()
  }
})

test('saved state has no URL, title, credentials or temporary boost and private media has no progress key', async () => {
  const { p, saved, dispose } = setup()
  p.speed = 1.5
  p.activeRate = 3
  p.persist(50000)
  assert.equal(saved.get('playbackRate'), 1.5)
  assert.equal(saved.get(p.progressKey()), 50000)
  assert.doesNotMatch(JSON.stringify([...saved]), /private-path|local.mp4/)
  for (const url of ['https://example.test/a?token=fixture','https://a:b@example.test/a', 'https://host/a#ref']) {
    saved.clear()
    p.currentUrl = url
    p.persist(70000)
    assert.equal(p.protectedMedia(), true)
    assert.equal(saved.has('private-media'), false)
    assert.doesNotMatch(JSON.stringify([...saved]), /fixture|https:|local.mp4|70000/)
  }
  await dispose()
})

test('a revoked account shuts the stream and player, then closes exactly once', () => {
  const { p, actions } = setup()
  p.checkAccount = () => false
  p.stream = { close: () => actions.push('stream') }
  p.playCurrent()
  p.playCurrent()
  assert.equal(actions.filter(v => v === 'close').length, 1)
  assert.equal(actions.includes('play'), false)
  assert.equal(actions.includes('stream'), true)
  assert.equal(actions.includes('release'), true)
})

test('controls wait for playback inactivity, stay for audio and open menus, and reappear on pause', async t => {
  t.mock.timers.enable({apis:['setTimeout']})
  const {p,dispose} = setup()
  const events = []
  p.appearance = {controls: (_,visible) => events.push(visible)}
  p.setControls(true)
  t.mock.timers.tick(2700)
  p.flip('速度')
  t.mock.timers.tick(5000)
  assert.equal(p.showControls,true)
  assert.equal(p.closePanel(),true)
  assert.equal(p.closePanel(),false)
  t.mock.timers.tick(3001)
  assert.equal(p.showControls,false)
  await p.onState(p.player,'paused',0)
  assert.equal(p.showControls,true)
  p.isAudio=true
  p.playing=true
  p.autoHideControls()
  t.mock.timers.tick(9000)
  assert.deepEqual(events,[true,false,true])
  await dispose()
})

test('player keeps its surface in portrait, wide and narrow split layouts while resizing an open panel', async () => {
  const {p,dispose} = setup()
  p.flip('字幕')
  const surface=p.surface
  for (const [width,height,short,side] of [[365,814,false,0],[814,365,true,334],[0,0,true,334],[380,454,true,0],[1280,800,false,384]]) {
    p.resizePlayer({width,height})
    assert.equal(p.sideWidth,side)
    assert.equal(p.shortPlayer,short)
    assert.equal(p.panel,'字幕')
    assert.equal(p.surface,surface)
  }
  await dispose()
})
