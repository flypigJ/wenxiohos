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

test('Quark and UC leave login after a validated first page and continue large roots in native mode',async()=>{
  const source = readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets',import.meta.url),'utf8')
  const watch = source.match(/^  private watchLogin\(\)[^]*?\n  }/m)[0]
  const create = new Function('providers','hostOf','loginUrl','needsPage','DriveLogin','Presence','AccountStore',
    stripTypeScriptTypes('class Panel {\n'+watch+'\n}',{mode:'transform'})+';return new Panel()')
  for (const [platform,size] of [['uc',50],['quark',100]]) {
    for (const count of [size-1,size]) {
      const events = []
      class Drive {
        loginPageSize = size
        async connect(){events.push('member')}
        async list(parent,firstOnly) {
          events.push([parent,firstOnly])
          return Array.from({length:count},(_,i)=>({id:String(i+1)}))
        }
        close(){events.push('close')}
      }
      const Login = load({WebCookieManager:{fetchCookie:async()=> '__pus=one; __puus=two'}},Drive,()=>1,()=>{})
      const panel = Object.assign(create([{id:platform,home:'home'}],v=>v,(_,home)=>home,()=>false,
        Login,{Active:'active'},{watching:()=>()=>true}), {
        web:true,accountPage:true,domain:'home',link:{platform},nativeDrive:()=>true,folderStamp:0,
        onPresence(){},terms:{bind(){}},onCapacity(){},accountInfo:()=>'',bindFavorites(){},resumeStack:[],
        capacity(){events.push('done')},loadDrive(path){events.push(['full',path,this.web,this.drive])}
      })
      panel.watchLogin()
      await flush()
      assert.equal(panel.web,false)
      assert.equal(panel.drive,true)
      assert.deepEqual(events,['member',['0',true],count===size?['full',[],false,true]:'done'])
    }
  }
})

test('Baidu requires a valid first directory page, while optional quota is absent from the login path',async()=>{
  for(const failed of [true,false]) {
    let directory=0,attempts=0,accepted=0
    class Drive {
      loginPageSize = 100
      async connect(){attempts++; throw Error('quota unavailable')}
      async list(id,firstOnly) {
        assert.equal(id,'0')
        assert.equal(firstOnly,true)
        directory++
        if(failed) throw Error('登录已过期')
        return [{name:'valid'}]
      }
      close(){}
    }
    const Login=load({WebCookieManager:{fetchCookie:async()=> 'BDUSS=synthetic'}},Drive,()=>1,()=>{})
    const watch=new Login()
    watch.start('baidu',()=>{accepted++})
    await flush()
    assert.equal(attempts,0)
    assert.equal(directory,1)
    assert.equal(accepted,failed?0:1)
    watch.stop()
  }
})
