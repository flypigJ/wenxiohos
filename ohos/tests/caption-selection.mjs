// Only the real controller's selection state and timing. No filesystem writes,
// media objects, permissions, cookies, network access or provider operations.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const source = file => readFileSync(new URL('../entry/src/main/ets/media/' + file, import.meta.url), 'utf8')
  .replace(/^import [^']*'[^']*'\s*$/gm, '')
const controller = source('MediaPanel.ets').split(/  @(?:Local)?Builder/)[0]
  .replace(/^export \{ MediaItem \}/m, '').replace(/@Component\s+export struct /, 'class ')
  .replace(/@(Prop|State) /g, '') + '\n}'
const loaders = ['PlaybackModel.ts', 'MediaFormat.ts'].map(name => source(name).replace(/^export /gm, ''))
const build = new Function('deviceInfo', 'media', 'Scroller', 'XComponentController', 'FolderCaptions',
  stripTypeScriptTypes([...loaders, controller].join('\n'), { mode: 'transform' }) + '\nreturn MediaPanel')

function controllerState() {
  const actions = []
  const readers = []
  class Reader {
    async load(resolve, current, length) {
      readers.push(this)
      assert.equal(length, 1)
      this.current = current
      await resolve(current, undefined)
      return new Promise(done => { this.complete = label => done([{ start: 2000, end: 3200, text: label }]) })
    }
    close() { this.closed = true }
  }
  const Panel = build({ sdkApiVersion: 26 }, { PlaybackSpeed: {}, MediaDescriptionKey: {
    MD_KEY_TRACK_TYPE: 'type', MD_KEY_TRACK_INDEX: 'index', MD_KEY_LANGUAGE: 'language'
  }, MediaType: { MEDIA_TYPE_AUD: 0, MEDIA_TYPE_SUBTITLE: 1 } }, class {}, class {}, Reader)
  const p = new Panel()
  const sidecars = Array.from({ length: 18 }, (_, i) => ({ title: String(i), bytes: 1, automatic: i === 0,
    refresh(valid, register, fast) { assert.equal(valid(), true); assert.equal(fast, false); actions.push(i) } }))
  Object.assign(p, { ready: true, cloud: true, folder: {}, foreground: true, playhead: 2300,
    currentIndex: 0, sidecars, autoAvailable: true, captionPages: 2, closePanel() { this.panel = '' },
    player: { async getTrackDescription() { return [{ type: 1, index: 5 }] }, async getSelectedTracks() { return [] },
      async selectTrack() {} }, tip: assert.fail })
  p.showCaptionPage(0)
  return { p, readers, actions }
}
const flush = () => new Promise(resolve => setImmediate(resolve))

test('auto-read waits for native track selection and respects disabled, audio, manual and background states', async () => {
  for (const reason of ['native', 'disabled', 'audio', 'manual-only', 'manual', 'deferred']) {
    const { p, actions, readers } = controllerState()
    if (reason === 'native') p.player.getSelectedTracks = async () => [5]
    if (reason === 'disabled') p.autoCaptions = false
    if (reason === 'audio') p.isAudio = true
    if (reason === 'manual-only') p.sidecars[0].automatic = undefined
    if (reason === 'deferred') p.foreground = false
    const prepared = p.readTracks(p.player, p.generation)
    if (reason === 'manual') p.useCaptions([], -1)
    await prepared
    assert.deepEqual(actions, [], reason)
    if (reason !== 'deferred') continue
    p.foreground = true
    p.startAutoCaptions()
    p.startAutoCaptions()
    await flush()
    assert.deepEqual(actions, [0])
    readers[0].complete('A')
    await flush()
    assert.equal(p.sidecar, 0)
    assert.equal(p.caption, 'A')
  }
})

test('a manual selection on page two wins against a late automatic result', async () => {
  const { p, actions, readers } = controllerState()
  await p.readTracks(p.player, p.generation)
  await flush()
  assert.equal(p.sidecarNames.length, 16)
  p.showCaptionPage(1)
  assert.deepEqual(p.sidecarNames, ['16', '17'])
  const chosen = p.chooseSidecar(p.captionIndex(1))
  await flush()
  assert.deepEqual(actions, [0, 17])
  assert.equal(readers[0].closed, true)
  assert.equal(readers[0].current(), false)
  readers[1].complete('B')
  await chosen
  readers[0].complete('A')
  await flush()
  assert.equal(p.caption, 'B')
  assert.equal(p.sidecar, 17)
  assert.equal(p.loadingCaption, -1)
})

test('native selection, cancellation, episode and authorization changes discard a late automatic result', async () => {
  for (const reason of ['native', 'cancel', 'episode', 'disabled', 'expired']) {
    const { p, readers } = controllerState()
    await p.readTracks(p.player, p.generation)
    await flush()
    if (reason === 'native') await p.selectTrack(5, true)
    if (reason === 'cancel') await p.chooseSidecar(0)
    if (reason === 'episode') p.currentIndex++
    if (reason === 'disabled') p.autoCaptions = false
    if (reason === 'expired') p.expired = true
    assert.equal(readers[0].current(), false)
    readers[0].complete('A')
    await flush()
    assert.equal(p.sidecar, -1)
    assert.equal(p.caption, '')
    assert.equal(p.loadingCaption, -1)
    if (reason === 'native') assert.equal(p.selectedSubtitle, 5)
  }
})

test('positive and negative subtitle delay recalculate the visible cue immediately, including when paused', () => {
  const { p } = controllerState()
  p.useCaptions([{ start:2000, end:3200, text:'A' }], -1)
  assert.equal(p.caption, 'A')
  p.changeSubtitleDelay(409)
  assert.equal(p.delayLabel(), '+0.4 秒')
  assert.equal(p.caption, '')
  p.playhead = 1800
  p.changeSubtitleDelay(-200)
  assert.equal(p.caption, 'A')
  p.changeSubtitleDelay(-11000)
  assert.equal(p.subtitleDelay, -10000)
  p.changeSubtitleDelay(11000)
  assert.equal(p.subtitleDelay, 10000)
})

// Native selection promises can resolve after a more recent input.
function delayedTracks() {
  const { p } = controllerState()
  const calls = [], inflight = new Map(), actual = new Set([1,5]), errors = []
  p.tip = value => errors.push(value)
  p.selectedAudio = 1
  p.selectedSubtitle = 5
  p.audioTracks = [{index:1}, {index:2}, {index:3}]
  p.subTracks = [{index:5}, {index:6}]
  p.player.getSelectedTracks = async () => [...actual]
  p.player.selectTrack = index => new Promise((resolve,reject) => {
    calls.push(index)
    inflight.set(index, (fail = false) => {
      inflight.delete(index)
      if (fail) { reject(new Error('no decoder')); return }
      for (const value of actual) if ((value >= 5) === (index >= 5)) actual.delete(value)
      actual.add(index)
      resolve()
    })
  })
  return {p,calls,errors,actual,complete: async (index,fail) => {
    assert.ok(inflight.has(index), 'missing dispatch of track ' + index)
    inflight.get(index)(fail)
    await flush()
  }}
}

test('audio and embedded subtitles settle independently even when the later selection completes first', async () => {
  const { p, complete, actual } = delayedTracks()
  const audio = p.selectTrack(2,false)
  const sub = p.selectTrack(6,true)
  await complete(6)
  await complete(2)
  await Promise.all([audio,sub])
  assert.equal(p.selectedAudio,2)
  assert.equal(p.selectedSubtitle,6)
  assert.deepEqual(actual,new Set([2,6]))
})

test('rapid track taps reconcile the last choice with the player, including tapping the original again', async () => {
  const { p, calls, complete, actual } = delayedTracks()
  const requests = [2,3,1].map(index => p.selectTrack(index,false))
  await complete(2)
  assert.deepEqual(calls,[2,1])
  await complete(1)
  await Promise.all(requests)
  assert.deepEqual(actual,new Set([1,5]))
  assert.equal(p.selectedAudio,1)
})

test('disabling captions beats an old subtitle switch without discarding a concurrent audio change', async () => {
  const { p, complete, calls } = delayedTracks()
  p.selectTrack(2,false)
  p.selectTrack(6,true)
  p.useCaptions([], -1)
  await complete(6)
  await complete(2)
  assert.equal(p.selectedAudio,2)
  assert.equal(p.integratedSubtitles,false)
  p.selectTrack(5,true)
  assert.deepEqual(calls,[2,6,5])
  await complete(5)
  assert.equal(p.integratedSubtitles,true)
  assert.equal(p.selectedSubtitle,5)
})
