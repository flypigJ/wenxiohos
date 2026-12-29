import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const src=['AccountCookies.ets','DriveLogin.ets'].map(file=>
  readFileSync(new URL('../entry/src/main/ets/cloud/'+file,import.meta.url),'utf8')).join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('webview','Personal','setInterval','clearInterval',
  stripTypeScriptTypes(src,{mode:'transform'})+'\nreturn DriveLogin')
const flush=()=>new Promise(resolve=>setImmediate(resolve))

function login() {
  const state={raw:'',count:0,closed:0,accepted:0,stopped:0,tick:()=>{},root:async()=>[]}
  class Account {
    async connect(){ state.count++ }
    async list(parent){ assert.equal(parent,'0'); return state.root() }
    close(){ state.closed++ }
  }
  const Login=load({WebCookieManager:{fetchCookie:async url=>{
    assert.equal(new URL(url).origin,'https://drive-pc.quark.cn')
    return state.raw
  }}},Account,callback=>{state.tick=callback;return 1},()=>{state.stopped++})
  state.watch=new Login()
  state.watch.start('quark',(_account,files)=>{state.accepted++;state.files=files})
  return state
}

test('desktop login waits for a valid session and returns the native root only once', async()=>{
  const state=login()
  await flush()
  state.raw='__pus=one; fake__puus=two'
  state.tick()
  await flush()
  assert.equal(state.count,0)
  state.raw='__pus=one; __puus=two'
  state.root=async()=>[{id:'example'}]
  state.tick()
  state.tick()
  await flush()
  state.tick()
  await flush()
  assert.equal(state.count,1)
  assert.equal(state.accepted,1)
  assert.deepEqual(state.files,[{id:'example'}])
  assert.equal(state.stopped,1)
  assert.equal(state.closed,0)
})

test('expired cookies or leaving during validation cannot redirect the user',async()=>{
  for(const close of [true,false]){
    const state=login()
    await flush()
    state.raw='__pus=one; __puus=two'
    state.root=async()=>{if(close) state.watch.stop(); else throw Error('401'); return []}
    state.tick()
    await flush()
    assert.equal(state.accepted,0)
    assert.equal(state.closed,1)
    state.watch.stop()
  }
})
