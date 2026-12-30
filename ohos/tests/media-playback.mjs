// Exercise the actual controller methods with offline AVPlayer callbacks.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { BoostControl, FIXED_RATES, RateQueue, orderedEpisodes, preferredRate, resumeAt }
  from '../entry/src/main/ets/media/PlaybackModel.ts'

const source = file => readFileSync(new URL('../entry/src/main/ets/media/' + file, import.meta.url), 'utf8')
const panel = source('MediaPanel.ets').split(/  @(?:Local)?Builder/)[0]
  .replace(/^import [^']*'[^']*'\s*$/gm, '').replace(/^export \{ MediaItem \}/m, '')
  .replace(/@Component\s+export struct /, 'class ').replace(/@(Prop|State) /g, '') + '\n}'
const model = ['PlaybackModel.ts','purapily/utils/PlaybackGesture.ets','purapily/utils/PlaybackViewport.ts',
  'purapily/services/PlaybackSeek.ets','purapily/services/PlaybackSleepTimer.ets',
  'purapily/utils/PlaybackStallMonitor.ets','purapily/services/PlaybackObservation.ets']
  .map(file => source(file).replace(/^import .+$/gm,'').replace(/^export /gm, '')).join('\n')
const privateSource = source('OnlineReader.ets').split('export function previewError')[0]
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const clock = source('MediaFormat.ts').replace(/^export /gm, '')
const build = new Function('deviceInfo', 'media', 'TouchType', 'Scroller', 'XComponentController', 'touchFeedback',
  'online', 'PiPWindow', stripTypeScriptTypes([model, privateSource, clock, panel].join('\n'), { mode: 'transform' }) + '\nreturn MediaPanel')

function setup(version = 26, pip) {
  const speeds = [], saved = new Map(), actions = [], loads = []
  const PlaybackSpeed = Object.fromEntries(FIXED_RATES.map((value, i) =>
    ['SPEED_FORWARD_' + value.toFixed(2).replace('.', '_') + '_X', i]))
  const Panel = build({ sdkApiVersion: version }, { PlaybackSpeed, SeekMode: { SEEK_CLOSEST: 2 }, VideoScaleType: { VIDEO_SCALE_TYPE_SCALED_ASPECT: 2 } }, { Down: 0, Move: 1, Up: 2, Cancel: 3 },
    class {}, class {}, () => {}, url => /^https?:/.test(url), pip)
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

test('PuraPily fits the stream to the viewport, without using header, timeline, safe area or drawer heights', async () => {
  for (const version of [18, 20, 26]) {
    const {p,dispose} = setup(version)
    try {
      p.player.width = 1920
      p.player.height = 1080
      p.configureVideo(p.player)
      assert.equal(p.player.videoScaleType,version >= 20 ? 2 : undefined)
      p.resizePlayer({width:'2848vp', height:'1276vp'})
      const surface = p.surface, frame = p.frame
      assert.equal(frame.height,1276)
      assert.equal(frame.width,1276*16/9)
      for(const visible of [false,true,false,true]){
        p.setControls(visible)
        p.safeLeft = visible ? 76 : 0
        p.safeTop = visible ? 133 : 0
        p.barHeight = visible ? 210 : 0
        p.flip('速度')
        p.resizePlayer({width:2848,height:1276})
        assert.equal(p.surface,surface)
        assert.equal(p.frame,frame)
        p.closePanel()
      }
      p.resizePlayer({width:2772,height:1045})
      assert.equal(p.frame.height,1045)
      p.videoSize(720,1280)
      assert.equal(p.frame.width,1045*9/16)
      p.resizePlayer({width:360,height:820})
      assert.deepEqual(p.frame,{width:360,height:640})
      p.resizePlayer({width:0,height:0})
      assert.deepEqual(p.frame,{width:360,height:640})
    } finally { await dispose() }
  }
})

test('vertical drag locks to the initial half of the playback area and never seeks or changes global sound', async t => {
  t.mock.timers.enable({apis:['setTimeout']})
  const {p,touch,actions,dispose} = setup()
  const brightness = [], volumes = []
  try {
    p.displayId = 11
    p.appearance = {brightness: id => id === 11 ? 0.4 : undefined,
      setBrightness: (id, value) => {brightness.push([id,value]); return true}}
    p.player.setVolume = value => volumes.push(value)
    p.resizePlayer({width:800,height:400})
    p.screenTouch({type:0,touches:[{x:160,windowX:490,windowY:160}]})
    p.moveSurface(9,-9)
    assert.equal(p.levelKind,'')
    p.moveSurface(3,-82)
    assert.equal(p.levelKind,'sun')
    assert.equal(p.levelValue,0.65)
    p.moveSurface(450,-500)
    assert.deepEqual(brightness,[[11,0.65],[11,1]])
    assert.deepEqual(volumes,[])
    p.moveSurface(0,0)
    assert.equal(p.levelValue,0.4)
    touch(2)
    p.finishSurface(false)
    assert.equal(p.adjustingLevel,false)
    t.mock.timers.tick(680)
    assert.equal(p.levelKind,'')
    touch(0,401,24)
    p.moveSurface(0,152)
    assert.equal(p.levelKind,'volume')
    p.moveSurface(-600,520)
    p.moveSurface(0,0)
    assert.deepEqual(volumes,[0.5,0,1])
    p.screenTouch({type:1,touches:[{},{}]})
    p.moveSurface(0,-250)
    assert.equal(p.levelKind,'')
    assert.equal(p.drag,'')
    assert.deepEqual(actions,[])
    assert.equal(brightness.length,3)
  } finally { await dispose() }
})

test('one-finger seek ignores diagonal jitter, reverses cleanly and commits at most one target on release', async () => {
  const {p,touch,actions,dispose} = setup()
  try {
    p.resizePlayer({width:365,height:814})
    p.duration=7200000
    p.playhead=3600000
    for(const direction of [1,-1]){
      touch(0,90,80)
      p.moveSurface(direction*30,30)
      assert.equal(p.drag,'')
      p.moveSurface(direction*50,3)
      assert.equal(p.drag,'seek')
      p.beginHold()
      assert.equal(p.holding,false)
      p.moveSurface(0,0)
      touch(2)
      p.finishSurface(false)
      assert.equal(p.playhead,3600000)
    }
    touch(0,110,80)
    p.moveSurface(140,20)
    touch(3)
    p.finishSurface(false)
    assert.equal(p.playhead,3600000)
    assert.deepEqual(actions,[])
    touch(0,92,80)
    p.moveSurface(24+365/2,10)
    p.moveSurface(24+365/2,380)
    touch(2)
    p.finishSurface(false)
    p.finishSurface(false)
    assert.deepEqual(actions,[4032000])
    p.sliderChange(true,6000)
    p.cancelScrub()
    assert.equal(p.playhead,4032000)
  } finally { await dispose() }
})

test('foreground restores the position of a local player prepared offscreen before playing it', async () => {
  const {p,actions,saved,dispose} = setup()
  try {
    p.foreground=false
    p.playing=false
    p.player.duration=120000
    saved.set(p.progressKey(),43000)
    p.readTracks=p.bindSession=p.showHint=()=>{}
    await p.onState(p.player,'prepared',0)
    assert.deepEqual(actions,[])
    p.lifecycle.onApplicationForeground()
    assert.deepEqual(actions,[43000,'play'])
    p.lifecycle.onApplicationForeground()
    assert.deepEqual(actions,[43000,'play'])
  } finally { await dispose() }
})

test('screen lock only exposes unlock, blocks accidental touches and is distinct from a locked rate', async t => {
  t.mock.timers.enable({apis:['setTimeout']})
  const {p, actions, touch, dispose} = setup()
  try {
    p.resizePlayer({width:814,height:365})
    p.toggleScreenLock()
    assert.equal(p.screenLocked,true)
    assert.equal(p.showControls,false)
    assert.equal(p.locked,false)
    touch(0,600,110)
    p.moveSurface(180,10)
    p.beginHold()
    touch(2)
    p.finishSurface(false)
    p.tapSurface(true)
    assert.equal(p.showControls,true)
    assert.equal(p.holding,false)
    assert.deepEqual(actions,[])
    assert.equal(p.playhead,0)
    t.mock.timers.tick(3001)
    assert.equal(p.showControls,false)
    p.tapSurface(false)
    assert.equal(p.showControls,true)
    assert.equal(p.backFromPlayer(),true)
    assert.equal(p.screenLocked,false)
    assert.equal(p.showControls,true)
    assert.equal(p.backFromPlayer(),false)
    p.tapSurface(true)
    assert.deepEqual(actions,['pause'])
  } finally { await dispose() }
})

test('filling the window crops symmetrically, never stretches, and restores fit on request', async () => {
  const {p,dispose}=setup()
  try {
    p.resizePlayer({width:812,height:364})
    p.videoSize(1920,1080)
    const fit=p.frame
    p.flip('画面')
    p.setFrameMode(true)
    assert.equal(p.frame.width,812)
    assert.ok(p.frame.height>364)
    assert.equal(p.frame.height/812,9/16)
    p.zoom=2
    p.setFrameMode(false)
    assert.deepEqual(p.frame,fit)
    assert.equal(p.zoom,1)
    assert.equal(p.sourceLabel(),'1080P')
    p.resizePlayer({width:360,height:810})
    p.videoSize(1080,1920)
    assert.equal(p.sourceLabel(),'1080P')
    p.setFrameMode(true)
    assert.equal(p.frame.height,810)
    assert.equal(p.frame.width/810,9/16)
  } finally { await dispose() }
})

test('repeated seeks keep the last position and cannot issue new commands to another episode',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {p,actions,dispose}=setup()
  try {
    for (const target of [3000,6000,30000]) assert.ok(p.seek(target))
    assert.deepEqual(actions,[3000])
    assert.equal(p.playhead,30000)
    assert.equal(p.completeSeek(),true)
    assert.deepEqual(actions,[3000,30000])
    assert.equal(p.completeSeek(),false)
    p.seek(12000)
    p.seek(23000)
    t.mock.timers.tick(1501)
    assert.deepEqual(actions,[3000,30000,12000,23000])
    p.seek(46000)
    p.generation++
    await dispose()
    t.mock.timers.tick(2000)
    assert.equal(actions.includes(46000),false)
    assert.equal(p.seekQueue.hasPending(),false)
  } finally { await dispose() }
})

test('stall observation ignores a growing buffer and pauses, and releases all callbacks on exit',async t=>{
  t.mock.timers.enable({apis:['setTimeout','setInterval','Date'],now:50000})
  const {p,dispose}=setup()
  p.surfaceStarted=true
  try {
    p.observePlayback(0)
    p.observation.cancelFirstFrame()
    p.observation.setBuffering(true)
    for(let i=0;i<12;i++){
      p.bufferedUntil+=800
      t.mock.timers.tick(1000)
    }
    assert.equal(p.playbackDelayed,false)
    p.playing=false
    t.mock.timers.tick(9000)
    assert.equal(p.playbackDelayed,false)
    p.playing=true
    t.mock.timers.tick(9000)
    assert.equal(p.playbackDelayed,true)
    await dispose()
    t.mock.timers.tick(40000)
    assert.equal(p.observation,undefined)
    assert.equal(p.playbackDelayed,false)
  } finally { await dispose() }
})

test('expired sleep timer cancels an automatic foreground resume and does not affect the next page',async t=>{
  t.mock.timers.enable({apis:['setTimeout','setInterval','Date'],now:50000})
  const {p,actions,dispose}=setup()
  try {
    p.tip=()=>{}
    p.schedule(15)
    p.playing=false
    p.resumeOnShow=true
    p.foreground=false
    t.mock.timers.setTime(50000+15*60000+1)
    p.lifecycle.onApplicationForeground()
    assert.deepEqual(actions,[])
    assert.equal(p.nap,0)
    p.schedule(30)
    p.schedule(0)
    p.playing=true
    t.mock.timers.tick(31*60000)
    assert.deepEqual(actions,[])
  } finally { await dispose() }
})

test('the PuraPily surface stays mounted through resize, waits past a zero id and stops after cancellation',async t=>{
  t.mock.timers.enable({apis:['setTimeout','Date'],now:5000})
  const nodes=[]
  const typeNode={createNode(_ui,kind,params) {
    const attribute={width(value) {this.w=value;return this},height(value){this.h=value;return this}}
    const node={kind,attribute,controller:params?.controller,appendChild(child){this.child=child}}
    nodes.push(node)
    return node
  }}
  const buildNodes=new Function('NodeController','XComponentType','typeNode',
    stripTypeScriptTypes(source('purapily/services/PlayerSurfaceNode.ets').replace(/^import .+$/gm,'')
      .replace(/^export /gm,''),{mode:'transform'})+'\nreturn {PlayerSurface,PlayerSurfaceHost}')
  const {PlayerSurface,PlayerSurfaceHost}=buildNodes(class {},{SURFACE:0},typeNode)
  let id='0'
  const controller={getXComponentSurfaceId:()=>id}
  const host=new PlayerSurfaceHost(new PlayerSurface(controller))
  const root=host.makeNode({})
  assert.equal(root.child.controller,controller)
  const waiting=host.waitSurface(()=>true)
  t.mock.timers.tick(32)
  id='550001'
  t.mock.timers.tick(16)
  assert.equal(await waiting,id)
  for(const [width,height] of [[365,814],[648,365],[814,458],[648,365]]){
    host.aboutToResize({width,height})
    assert.deepEqual([root.child.attribute.w,root.child.attribute.h],[width,height])
    assert.equal(root.child.controller,controller)
  }
  assert.equal(nodes.length,2)
  id=''
  let active=true
  const cancelled=host.waitSurface(()=>active)
  active=false
  id='550002'
  t.mock.timers.tick(16)
  assert.equal(await cancelled,'')
  typeNode.createNode=()=>{throw Error('no UI context')}
  const fallback=new PlayerSurfaceHost(new PlayerSurface(controller))
  assert.equal(fallback.makeNode({}),null)
  assert.equal(await fallback.waitSurface(()=>true),'')
})

test('player subpanels return to their entry point and never resize the video', async () => {
  const {p,dispose} = setup()
  try {
    p.safeTop = 18
    p.safeBottom = 12
    p.resizePlayer({width:814, height:365})
    p.videoSize(1920,1080)
    const original = p.frame
    p.flip('设置')
    p.flip('画面')
    assert.equal(p.panelTitle(),'画面')
    assert.equal(p.backFromPlayer(),true)
    assert.equal(p.panel,'设置')
    assert.equal(p.backFromPlayer(),true)
    assert.equal(p.panel,'')
    assert.equal(p.backFromPlayer(),false)
    p.flip('画面')
    assert.equal(p.backFromPlayer(),true)
    assert.equal(p.panel,'')
    assert.deepEqual(p.frame,original)
    p.flip('速度')
    p.chooseRate(2.5,true)
    assert.equal(p.panelTitle(),'倍速')
    assert.equal(p.speed,1)
    assert.equal(p.holdRate,2.5)
    p.chooseRate(1.5,false)
    assert.equal(p.speed,1.5)
    assert.equal(p.panel,'')
    assert.deepEqual(p.frame,original)
  } finally { await dispose() }
})

test('back exits episode search first and restores the sorted list in portrait and landscape', async () => {
  const {p,dispose} = setup()
  try {
    p.playlist = [{title:'02.mp4'}, {title:'01.mp4'}, {title:'03.mp4'}]
    p.currentIndex = 0
    p.reorder(1)
    const ordered = p.ordered.slice()
    p.resizePlayer({width:814,height:365})
    p.flip('选集')
    p.toggleEpisodeSearch()
    p.searchEpisodes('03')
    assert.deepEqual(p.episodeRows,[2])
    p.resizePlayer({width:365,height:814})
    assert.equal(p.findingEpisode,true)
    assert.equal(p.backFromPlayer(),true)
    assert.deepEqual(p.episodeRows,ordered)
    assert.equal(p.episodeQuery,'')
    assert.equal(p.panel,'选集')
    assert.equal(p.findingEpisode,false)
    assert.equal(p.backFromPlayer(),true)
    assert.equal(p.panel,'')
  } finally { await dispose() }
})

test('an unsupported normal rate is not re-selected or persisted on the next play', async () => {
  const {p,saved,dispose} = setup()
  const calls = [], notices = []
  p.tip = label => notices.push(label)
  p.player.setPlaybackRate = rate => { calls.push(rate); throw Error('unsupported') }
  try {
    p.chooseRate(3,false)
    assert.equal(p.speed,1)
    assert.equal(p.activeRate,1)
    p.persist(30000)
    assert.equal(saved.get('playbackRate'),1)
    await p.onState(p.player,'playing',0)
    assert.deepEqual(calls,[3])
    assert.equal(notices.length,1)
  } finally { await dispose() }
})

test('a failed boost restores the last ordinary rate even after a previous boost was accepted', async () => {
  const {p,touch,speeds,saved,dispose} = setup()
  p.tip = () => {}
  try {
    p.chooseRate(1.5,false)
    p.acknowledgeRate(0,1.5)
    touch(0,80,120)
    p.beginHold()
    p.acknowledgeRate(0,2)
    p.boost.rate=3
    p.updateRate()
    p.player.getPlaybackRate = async () => 2
    await p.verifyRate(0,3)
    assert.deepEqual(speeds,[1.5,2,3,1.5])
    assert.equal(p.speed,1.5)
    assert.equal(p.activeRate,1.5)
    assert.equal(p.boost.active,false)
    p.persist(30000)
    assert.equal(saved.get('playbackRate'),1.5)
    touch(2)
  } finally { await dispose() }
})

function pipFixture() {
  const calls = [], callbacks = new Map(), created = Promise.withResolvers(), started = Promise.withResolvers()
  const instance = {
    on(event,handler) { callbacks.set(event,handler) },
    off(event) { callbacks.delete(event) },
    updateContentSize(w,h) { calls.push([w,h]) },
    async startPiP() { calls.push('start'); await started.promise; callbacks.get('stateChange')?.(2) },
    async stopPiP() { calls.push('stop'); callbacks.get('stateChange')?.(4) }
  }
  const {p} = setup(26,{
    PiPState:{ABOUT_TO_START:1,STARTED:2,ABOUT_TO_STOP:3,STOPPED:4,ERROR:6},
    PiPTemplateType:{VIDEO_PLAY:1},isPiPEnabled:()=>true,
    create() { calls.push('create'); return created.promise }
  })
  p.tip = assert.fail
  p.context = () => ({})
  p.videoSize(1920,1080)
  return {p,calls,callbacks,create:()=>created.resolve(instance),start:()=>started.resolve()}
}

test('rapid PiP taps create a single window, follow the next aspect ratio and release listeners', async () => {
  const {p,calls,callbacks,create,start} = pipFixture()
  try {
    const a = p.pictureInPicture(), b = p.pictureInPicture()
    create()
    start()
    await Promise.all([a,b])
    assert.deepEqual(calls.filter(v=>typeof v==='string'),['create','start'])
    assert.equal(p.pipActive,true)
    p.videoSize(1080,1920)
    assert.deepEqual(calls.at(-1),[1080,1920])
    await Promise.all([p.pictureInPicture(),p.pictureInPicture()])
    assert.equal(p.pipActive,false)
    assert.equal(calls.filter(v=>v==='stop').length,1)
  } finally { p.aboutToDisappear() }
  assert.equal(callbacks.size,0)
})

test('a pending PiP request cannot start for the next episode or remain open after navigation', async () => {
  for (const when of ['create','start']) {
    const {p,calls,callbacks,create,start} = pipFixture()
    const opening = p.pictureInPicture()
    if (when === 'start') {
      create()
      await new Promise(resolve=>setImmediate(resolve))
      p.aboutToDisappear()
    } else p.generation++
    create()
    start()
    await opening
    assert.deepEqual(calls.filter(v=>typeof v==='string'),when === 'create' ? ['create'] : ['create','start','stop'])
    assert.equal(callbacks.size,0)
    assert.equal(p.pipActive,false)
    if (!p.gone) p.aboutToDisappear()
  }
})
