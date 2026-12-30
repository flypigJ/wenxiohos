// Real window state changes with a delayed, offline Stage window.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import test from 'node:test'

const source = readFileSync(new URL('../entry/src/main/ets/core/WindowAppearance.ets', import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const build = new Function('window','deviceInfo',stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn windowAppearance')

async function platform(deviceType='phone') {
  const moves = []
  const visibility = new Map()
  const main = {
    orientation: 0,
    getPreferredOrientation() { return this.orientation },
    async setPreferredOrientation(value) { this.orientation = value; moves.push(value) },
    setWindowBackgroundColor(color) { this.background = color },
    async setWindowSystemBarProperties(style) { this.style = style },
    async setSpecificSystemBarEnabled(kind,on) { visibility.set(kind, on) }
  }
  const app = build({Orientation:{USER_ROTATION_LANDSCAPE:14,USER_ROTATION_PORTRAIT:13}},{deviceType})
  app.attach(main)
  app.theme(false)
  await app.pending
  return {app,main,moves,visibility}
}

test('only playback gets light status icons on a light phone and restores the latest system appearance',async()=>{
  const {app,main,visibility} = await platform()
  assert.equal(main.style.statusBarContentColor,'#000000')
  const id = app.enter()
  await app.pending
  assert.equal(main.style.statusBarContentColor,'#FFFFFF')
  assert.equal(main.style.navigationBarContentColor,'#FFFFFF')
  assert.equal(main.style.statusBarColor,'#00000000')
  app.controls(id,false)
  await app.pending
  assert.deepEqual([...visibility],[['status',false],['navigationIndicator',false]])
  app.theme(true)
  app.leave(id)
  await app.pending
  assert.deepEqual([...visibility],[['status',true],['navigationIndicator',true]])
  assert.equal(main.style.statusBarContentColor,'#FFFFFF')
  app.theme(false)
  await app.pending
  assert.equal(main.style.statusBarContentColor,'#000000')
})

test('wide and tall video, unknown sizes, near squares, opt-out, tablet and return preserve orientation policy',async()=>{
  for (const type of ['phone','tablet']) {
    const {app,main,moves} = await platform(type)
    const id = app.enter()
    for (const [auto,w,h] of [[true,1920,1080],[true,0,0],[true,NaN,4],[true,102,100],[true,1080,1920],
        [true,1080,1920],[false,1080,1920],[true,1920,1080]]) {
      app.video(id,auto,w,h)
      await app.pending
    }
    app.leave(id)
    await app.pending
    assert.deepEqual(moves,type==='phone'?[14,0,13,0,14,0]:[])
    assert.equal(main.orientation,0)
  }
})

test('a delayed system hide is undone even if the player exits before completion',async()=>{
  const {app,main,visibility} = await platform()
  const enable = main.setSpecificSystemBarEnabled
  let finish
  main.setSpecificSystemBarEnabled = async (key,visible) => {
    if(!visible && key==='status') await new Promise(resolve=>{finish=resolve})
    return enable(key,visible)
  }
  const id = app.enter()
  await app.pending
  visibility.set('status',true)
  visibility.set('navigationIndicator',true)
  app.controls(id,false)
  await new Promise(resolve=>setImmediate(resolve))
  app.leave(id)
  finish()
  await app.pending
  assert.deepEqual([...visibility],[['status',true],['navigationIndicator',true]])
  assert.equal(main.style.statusBarContentColor,'#000000')
})

test('early return and stale player callbacks cannot override a newer player or window',async()=>{
  const {app,main,moves,visibility} = await platform()
  let finish
  const rotate = main.setPreferredOrientation.bind(main)
  main.setPreferredOrientation = async next => {
    if(next===14) await new Promise(resolve=>{finish=resolve})
    await rotate(next)
  }
  const a = app.enter()
  app.video(a,true,1920,1080)
  await new Promise(resolve=>setImmediate(resolve))
  app.leave(a)
  const b = app.enter()
  app.video(b,true,360,480)
  app.leave(a)
  app.controls(a,false)
  app.video(a,true,3840,2160)
  finish()
  await app.pending
  assert.deepEqual(moves,[14,13])
  assert.equal(visibility.size,0)
  app.leave(b)
  await app.pending
  assert.equal(main.orientation,0)
  app.detach(main)
  app.video(b,true,100,50)
  app.theme(true)
  await app.pending
  assert.equal(main.style.statusBarContentColor,'#000000')
})

test('each bar restores independently when one visibility request fails', async () => {
  for (const failed of ['status','navigationIndicator']) {
    const {app,main,visibility} = await platform()
    const calls = []
    const apply = main.setSpecificSystemBarEnabled
    main.setSpecificSystemBarEnabled = async (key,on) => {
      if (on) calls.push(key)
      if (on && key===failed && calls.filter(x=>x===key).length===1) throw Error('window is transitioning')
      await apply(key,on)
    }
    const id = app.enter()
    app.controls(id,false)
    await app.pending
    app.leave(id)
    await app.pending
    assert.deepEqual([...visibility],[['status',true],['navigationIndicator',true]])
    assert.equal(calls.filter(x=>x===failed).length,2)
    assert.equal(calls.length,3)
  }
})

test('permanent visibility failure stays bounded, recovers on the next update, and ignores a retired stage', async () => {
  const {app,main,visibility}=await platform()
  const id=app.enter()
  app.controls(id,false)
  await app.pending
  let attempts=0
  const apply=main.setSpecificSystemBarEnabled
  main.setSpecificSystemBarEnabled=async (kind,on) => {
    if (kind==='navigationIndicator') {attempts++;throw Error('unsupported')}
    await apply(kind,on)
  }
  app.leave(id)
  await app.pending
  assert.equal(attempts,2)
  assert.equal(visibility.get('status'),true)
  assert.equal(visibility.get('navigationIndicator'),false)
  main.setSpecificSystemBarEnabled=apply
  app.theme(true)
  await app.pending
  assert.equal(visibility.get('navigationIndicator'),true)
  const next=app.enter()
  app.controls(next,false)
  app.detach(main)
  await app.pending
  assert.equal(visibility.get('status'),true)
})

test('an unfinished orientation change on a destroyed Stage cannot stall the replacement window',async()=>{
  const {app,main}=await platform()
  const next=await platform()
  let release
  main.setPreferredOrientation=async () => new Promise(resolve=>{release=resolve})
  const oldId=app.enter()
  app.video(oldId,true,1920,1080)
  await new Promise(resolve=>setImmediate(resolve))
  const prior=app.pending
  try {
    app.detach(main)
    app.attach(next.main)
    app.theme(false)
    const id=app.enter()
    app.video(id,true,1920,1080)
    app.controls(id,false)
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(next.main.orientation,14)
    assert.equal(next.main.style.statusBarContentColor,'#FFFFFF')
    assert.deepEqual([...next.visibility],[['status',false],['navigationIndicator',false]])
    app.leave(oldId)
    assert.equal(app.player,id)
  } finally {
    release()
    await prior
  }
})
