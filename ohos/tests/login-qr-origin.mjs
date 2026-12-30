// No browser, camera, album or actual codes. Exercise the native acceptance
// and save boundaries with synthetic, double-decoded ScanKit results.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const source=name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const web=source('WebCode.ets')
const code=source('LoginQr.ts')+'\n'+web.slice(0,web.indexOf('@Component'))+
  'class WebCode {\n'+web.slice(web.indexOf('  aboutToDisappear('),web.indexOf('  @Builder'))+'\n}'
const load=new Function('detectBarcode','scanCore','image','cropCode','grayFrame','photoAccessHelper','setTimeout','clearTimeout',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn WebCode')
const page='https://pan.quark.cn'
const short='https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532'
function fixture(platform='quark') {
  const state={platform,count:0,saved:0,created:0,released:0,raw:'',url:page,stamp:'same',timers:new Map(),box:{}}
  const scanner={ImageFormat:{},async decodeImage(){
    state.count++
    return {scanResults:[{originalValue:state.raw,scanCodeRect:{left:20,top:20,right:60,bottom:60}}]}
  }}
  const encode=async()=>{
    await state.onEncode?.()
    return state.bytes ?? new Uint8Array([137,80,78,71]).buffer
  }
  const kit={PixelMapFormat:{},createPixelMap:async()=>({release:async()=>{state.released++}}),
    createImagePacker:()=>({packToData:encode,
      release:async()=>{state.encoderReleased=(state.encoderReleased??0)+1}})}
  const photo={PhotoType:{IMAGE:1},ResourceType:{IMAGE_RESOURCE:2},
    MediaAssetChangeRequest:{createAssetRequest(ctx,type,extension){
      state.created++
      return {type,extension,addResource(kind,data){this.kind=kind;this.data=data}}
    }},
    getPhotoAccessHelper:()=>({async applyChanges(change){
      state.request=change
      if(state.failCommit)throw new Error('album')
      state.saved++
    }})}
  let timer=0
  const WebCode=load(scanner,{ScanType:{}},kit,()=>({side:64,rgba:null}),()=>null,photo,
    (action,delay)=>{state.timers.set(++timer,{action,delay});return timer},id=>state.timers.delete(id))
  const model=Object.assign(new WebCode(),{platform,reading:false,visible:false,saving:false,closed:false,codes:[],
    index:0,revision:1,expiry:-1,controller:{
      getUrl:()=>state.url,runJavaScript:async()=>JSON.stringify({box:state.box,stamp:state.stamp,frame:state.frame})},
    getUIContext:()=>({getHostContext:()=>({}),getPromptAction:()=>({showToast(){}})}),
    async fromPage(box,maps){await this.inspect(null,80,80,maps)}
  })
  return {model,state}
}

test('native decode excludes unrelated sites and non-login links, even after two identical scans',async()=>{
  const {model,state}=fixture()
  for(const raw of ['https://other.invalid/not-a-sign-in','https://pass.quark.cn.invalid/login',
    'https://pan.quark.cn/s/test','https://pan.quark.cn/#/share/test',
    'https://pan.quark.cn@other.invalid/login','//other.invalid/sign-in','http://pan.quark.cn/login',
    'https://pass.quark.cn:9000/qr','https://passport.baidu.com/v2/api/qrcode','javascript:alert(1)',
    'data:text/html,not-a-code','https://pass.quark.cn/login?redirect=https%3A%2F%2Fother.invalid',
    'https://pass.quark.cn/download/','https://pass.quark.cn/foo.apk','https://su.quark.cn/elsewhere',
    short+'&client_id=532',short+'&link=bad',short.replace('532','1337'),short.replace('fixture','')]){
    state.raw=raw
    const maps=[]
    await model.inspect(null,80,80,maps)
    assert.equal(maps.length,0)
  }
})

test('native decode keeps opaque codes and official destinations scoped to the requesting drive',async()=>{
  for(const [platform,raw] of [['quark','123456789'],['quark','abc-123_Def.='],['quark','aBc/Xz+93w=='],
    ['quark','https://pass.quark.cn/login/qr?t=fixture'],['quark',short],
    ['quark',short+'&ssb=weblogin&uc_param_str=&uc_biz_str=S%3Acustom%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401%7COPT%3ABACK_BTN_STYLE%400'],
    ['baidu','https://passport.baidu.com/v2/api/qrcode?sign=fixture'],['pan115','https://qrcodeapi.115.com/login/qr']]){
    const {model,state}=fixture(platform)
    state.raw=raw
    const maps=[]
    await model.inspect(null,80,80,maps)
    assert.equal(maps.length,1)
    assert.equal(state.count,2)
    if (raw.startsWith('https://')) {
      model.platform='uc'
      await model.inspect(null,80,80,maps)
      assert.equal(maps.length,1)
    }
  }
})

test('a replaced or expired code and a late page change cannot create album assets',async()=>{
  for(const change of ['unchanged','newCode','missing','otherSite','navigation','pendingNavigation']){
    const {model,state}=fixture()
    state.raw=short
    await model.extract()
    assert.equal(model.visible,true)
    if(change==='newCode')state.stamp='replaced'
    if(change==='missing')state.box=undefined
    if(change==='otherSite')state.url='https://other.invalid/'
    if(change==='navigation')model.revision++
    if(change==='pendingNavigation')model.controller.runJavaScript=async()=>{
      model.revision++;return JSON.stringify({box:state.box,stamp:'same'})
    }
    await model.save()
    assert.equal(state.created,change==='unchanged'?1:0)
    assert.equal(state.saved,state.created)
    assert.equal(model.visible,false)
    assert.equal(state.released,1)
    assert.equal(state.timers.size,0)
  }
})

test('the sheet stops displaying a code after the page consumes it, even without navigation',async()=>{
  const {model,state}=fixture()
  state.raw=short
  await model.extract()
  state.box=undefined
  const first=[...state.timers.values()].sort((a,b)=>a.delay-b.delay)[0]
  assert.ok(first.delay<=3000)
  await first.action()
  await new Promise(done=>setImmediate(done))
  assert.equal(model.visible,false)
  assert.equal(state.released,1)
  await model.save()
  assert.equal(state.created,0)
})

test('opaque login frames keep a shorter deadline and never outlive the web component',async()=>{
  const {model,state}=fixture()
  state.raw=short
  state.frame=true
  await model.extract()
  assert.equal(model.visible,true)
  assert.ok(Math.max(...[...state.timers.values()].map(timer=>timer.delay))<=15000)
  model.aboutToDisappear()
  assert.equal(state.timers.size,0)
  assert.equal(state.released,1)
  await model.save()
  assert.equal(state.created,0)
})

test('the album receives nothing if PNG encoding fails or the login changes during encoding',async()=>{
  for(const event of ['failure','empty','rotated','closed','expired','changed']){
    const {model,state}=fixture()
    state.raw=short
    await model.extract()
    state.onEncode=()=>{
      if(event==='failure')throw new Error('encoder')
      if(event==='empty')state.bytes=new ArrayBuffer(0)
      if(event==='rotated')state.stamp='second'
      if(event==='closed')model.aboutToDisappear()
      if(event==='expired')model.frame.deadline=Date.now()-1
      if(event==='changed')model.revision++
    }
    await model.save()
    assert.equal(state.created,0,event)
    assert.equal(state.saved,0,event)
    assert.equal(state.encoderReleased,1,event)
    assert.equal(model.saving,false,event)
    if(event==='failure'||event==='empty'){
      assert.equal(model.visible,true)
      model.dismiss()
    }
    assert.equal(model.visible,false,event)
    assert.equal(state.released,1,event)
    assert.equal(state.timers.size,0,event)
  }
})

test('a rejected album commit can be retried and a double tap only submits once',async()=>{
  const {model,state}=fixture()
  state.raw=short
  state.bytes=new Uint8Array([137,80,78,71,13,10,26,10]).buffer
  await model.extract()
  state.failCommit=true
  await model.save()
  assert.equal(model.visible,true)
  assert.equal(state.released,0)
  assert.equal(state.saved,0)
  state.failCommit=false
  await Promise.all([model.save(),model.save()])
  assert.equal(state.saved,1)
  assert.equal(state.created,2)
  assert.equal(state.request.type,1)
  assert.equal(state.request.kind,2)
  assert.equal(state.request.extension,'png')
  assert.equal(state.request.data,state.bytes)
  assert.equal(state.released,1)
  assert.equal(model.visible,false)
})
