// Real window state changes with a delayed, offline Stage window.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import test from 'node:test'

const source = readFileSync(new URL('../entry/src/main/ets/core/WindowAppearance.ets', import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const build = new Function('window','deviceInfo','display',stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn windowAppearance')

async function platform(deviceType='phone', sdkApiVersion=26) {
  const moves = []
  const visibility = new Map()
  const brightness = []
  const display = { getBrightnessInfo: id => ({ brightnessPosition: id === 7 ? .37 : .12 }) }
  const main = {
    orientation: 0,
    brightness: -1,
    isFocused() { return true },
    isWindowShowing() { return true },
    getWindowProperties() { return { displayId: 7, brightness: this.brightness } },
    async setWindowBrightness(value) { brightness.push(value); this.brightness = value },
    getPreferredOrientation() { return this.orientation },
    async setPreferredOrientation(value) { this.orientation = value; moves.push(value) },
    setWindowBackgroundColor(color) { this.background = color },
    async setWindowSystemBarProperties(style) { this.style = style },
    async setSpecificSystemBarEnabled(kind,on) { visibility.set(kind, on) }
  }
  const app = build({Orientation:{USER_ROTATION_LANDSCAPE:14,USER_ROTATION_PORTRAIT:13}},{deviceType,sdkApiVersion},display)
  app.attach(main)
  app.theme(false)
  await app.pending
  return {app,main,moves,visibility,brightness,display}
}

const turn = () => new Promise(resolve => setImmediate(resolve))

test('read the active display only when following the system, retain zero and restore the exact window setting', async()=>{
  for(const original of [-1,0,.23,1]){
    const {app,main,display,brightness}=await platform()
    main.brightness=original
    const id=app.enter()
    assert.equal(app.brightness(id), original === -1 ? 0.37 : original)
    display.getBrightnessInfo=()=>({brightnessPosition:0})
    assert.equal(app.brightness(id), original === -1 ? 0 : original)
    assert.equal(app.brightness(0),undefined)
    assert.equal(app.setBrightness(id+1,.6),false)
    for(const bad of [NaN,Infinity,-1,1.5])assert.equal(app.setBrightness(id,bad),false)
    assert.deepEqual(brightness,[])
    assert.equal(app.setBrightness(id,.72),true)
    await turn()
    assert.equal(app.brightness(id),.72)
    app.leave(id)
    await turn()
    assert.deepEqual(brightness,[.72,original])
    assert.equal(app.brightness(id),undefined)
    assert.equal(app.setBrightness(id,.3),false)
  }
})

test('legacy or unsupported display queries use a neutral starting point; no override without a readable active window', async()=>{
  for(const version of [18,25,26]){
    const {app,main,display,brightness}=await platform('tablet',version)
    const id=app.enter()
    let calls=0
    display.getBrightnessInfo=()=>{calls++; throw Error('unsupported')}
    assert.equal(app.brightness(id),.5)
    assert.equal(calls,version===26?1:0)
    for(const bad of [NaN,-.1,1.2]){
      main.brightness=bad
      assert.equal(app.setBrightness(id,.2),false)
    }
    main.brightness=.51
    main.isFocused=()=>false
    assert.equal(app.setBrightness(id,.2),false)
    main.isFocused=()=>true
    main.getWindowProperties=()=>{throw Error('destroyed')}
    assert.equal(app.brightness(id),undefined)
    assert.equal(app.setBrightness(id,.2),false)
    app.leave(id)
    assert.deepEqual(brightness,[])
  }
})

test('rapid slides coalesce, an unfocused delayed update is dropped, leaving cancels the trailing write',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {app,main,brightness}=await platform()
  const id=app.enter()
  for(const value of [.1,.2,.3,0]) assert.equal(app.setBrightness(id,value),true)
  assert.equal(app.brightness(id),0)
  await turn()
  assert.deepEqual(brightness,[.1])
  t.mock.timers.tick(60)
  await turn()
  assert.deepEqual(brightness,[.1,0])
  app.setBrightness(id,.9)
  main.isWindowShowing=()=>false
  t.mock.timers.tick(60)
  await turn()
  main.isWindowShowing=()=>true
  assert.equal(app.brightness(id),0)
  app.setBrightness(id,.8)
  app.setBrightness(id,.7)
  app.leave(id)
  await turn()
  t.mock.timers.tick(5000)
  await turn()
  assert.deepEqual(brightness,[.1,0,.8,-1])
})

test('old writes finish before a reset and new playback, and stage teardown never stalls a replacement',async()=>{
  const {app,main,brightness}=await platform()
  const set=main.setWindowBrightness.bind(main)
  let finish
  main.setWindowBrightness=async value=>{
    if(value===.3) await new Promise(resolve=>{finish=resolve})
    await set(value)
  }
  const first=app.enter()
  app.setBrightness(first,.3)
  app.setBrightness(first,.99)
  await turn()
  const next=app.enter()
  app.leave(first)
  assert.equal(app.setBrightness(first,.2),false)
  assert.equal(app.brightness(next),.37)
  app.setBrightness(next,.6)
  await turn()
  assert.deepEqual(brightness,[])
  finish()
  await turn()
  assert.deepEqual(brightness,[.3,-1,.6])
  app.leave(next)
  await turn()
  assert.deepEqual(brightness,[.3,-1,.6,-1])
  const old=app.enter()
  app.setBrightness(old,.3)
  await turn()
  app.detach(main)
  const other=await platform()
  app.attach(other.main)
  const current=app.enter()
  app.setBrightness(current,.1)
  await turn()
  assert.deepEqual(other.brightness,[.1])
  finish()
  await turn()
  assert.deepEqual(brightness.slice(-2),[.3,-1])
  assert.equal(app.brightness(current),.1)
  app.leave(current)
  await turn()
  assert.deepEqual(other.brightness,[.1,-1])
})

test('a failed adjustment does not claim success and a transient restore failure is retried once',async()=>{
  const {app,main,brightness}=await platform()
  const id=app.enter()
  const set=main.setWindowBrightness.bind(main)
  let resets=0
  main.setWindowBrightness=async value=>{
    if(value===.4 || (value===-1 && ++resets===1))throw Error('transitioning')
    await set(value)
  }
  app.setBrightness(id,.4)
  await turn()
  assert.equal(app.brightness(id),.37)
  app.leave(id)
  await turn()
  assert.equal(resets,2)
  assert.deepEqual(brightness,[-1])
})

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
