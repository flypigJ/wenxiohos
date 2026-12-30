// No live website, device data or credentials. These doubles model API semantics,
// including delayed writes and credential changes while the user is elsewhere.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const files = ['core/Providers.ts', 'cloud/AccountGroups.ts', 'cloud/drives/Protocol.ts', 'cloud/AccountCookies.ets', 'cloud/drives/Session.ets',
  'media/CloudMarks.ets', 'cloud/AccountStore.ets', 'cloud/drives/Transport.ets', 'cloud/DriveLogin.ets']
const source = files.map(file=>readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load = new Function('webview','relationalStore','preferences','util','rcp','Personal','setInterval','clearInterval','Date',
  stripTypeScriptTypes(source,{mode:'transform'}) +
  '\nreturn { AccountStore,accountCookie,accountFields,DriveTransport,DriveLogin,Presence }')

const quark='https://drive-pc.quark.cn/1/clouddrive/'
const uc='https://pc-api.uc.cn/1/clouddrive/'
const flush=()=>new Promise(done=>setImmediate(done))
const login=(platform,access,subject='')=>({platform,access,subject,device:'test-device',client:'',
  cookie:['quark','uc','pan115','baidu','weiyun','c139'].includes(platform)})

async function setup(storage=new Map()) {
  const state={reads:[],clears:[],writes:[],legacy:new Map(),isolated:new Map(),calls:[],status:200,root:[],connects:0}
  let now=Date.now()
  class Clock extends Date { static now() { return now } }
  state.advance=async(ms=8500)=>{now+=ms;state.tick?.();await flush()}
  const db={
    async createTransaction(){
      return {execute:async(sql,args)=>{
        if(!sql.startsWith('DELETE FROM file_favorites')&&!sql.startsWith('DELETE FROM shared_favorites')&&
          !sql.startsWith('DELETE FROM directory_history')) await db.executeSql(sql,args)
      },commit:async()=>{},rollback:async()=>{}}
    },
    async executeSql(sql,args){
      if(sql.includes('cloud_marks')) return
      if(sql.startsWith('DELETE')) storage.clear()
      if(!args) return
      assert.equal(sql,'INSERT OR REPLACE INTO sessions (provider,state) VALUES '+Array(args.length/2).fill('(?,?)').join(','))
      if(state.beforeSave) await state.beforeSave()
      for (let i=0;i<args.length;i+=2) storage.set(args[i],args[i+1])
    },
    async querySql(sql){
      const rows=sql.includes('cloud_marks')?[]:[...storage.entries()]
      let index=-1
      return {goToNextRow:()=>++index<rows.length,getString:column=>rows[index][column],close(){}}
    }
  }
  const sql={SecurityLevel:{S4:'private'},async getRdbStore(ctx,config){
    assert.equal(config.encrypt,true)
    assert.equal(config.securityLevel,'private')
    assert.equal(config.allowRebuild,false)
    return db
  }}
  const web={WebCookieManager:{
    async fetchCookie(url,privateMode=false){
      state.reads.push([url,privateMode])
      return (privateMode ? state.isolated : state.legacy).get(url)||''
    },
    clearAllCookiesSync(privateMode){
      assert.equal(privateMode,true)
      state.clears.push('private')
      state.isolated.clear()
    },
    configCookieSync(origin,data,priv,httpOnly) {
      state.writes.push({origin,data,priv,httpOnly})
    }
  },WebStorage:{deleteAllData(priv){assert.equal(priv,true)},deleteOrigin(origin){state.clears.push(origin)}}}
  const pref={getPreferencesSync:()=>({getSync:()=>false})}
  const rcp={Request:class{constructor(url,method,header){this.url=new URL(url);this.headers=header}},
    createSession(){return {close(){},async fetch(req){
      state.calls.push(req)
      if(state.reply) await state.reply()
      return {statusCode:state.status,toString:()=>'{}'}
    }}}}
  class Account {
    constructor(platform,auth,pinned) {
      this.name=''
      this.platform=platform
      this.auth=auth
      this.pinned=pinned
      this.total=40
      this.used=10
    }
    async connect() {
      state.connects++
      if(state.error) throw new Error(state.error)
      if(state.connect) await state.connect()
    }
    async identify() {if(state.profileError)throw new Error(state.profileError);return state.verifiedSubject??''}
    async capacity() {state.queried=true; if(state.capacity) await state.capacity(this)}
    async list() {
      if(typeof state.root==='function') return state.root(this)
      return state.root
    }
    close() {this.closed=true}
  }
  const api=load(web,sql,pref,{generateRandomUUID:()=>randomUUID()},rcp,Account,
    callback=>{state.tick=callback;return 1},()=>{},Clock)
  const {AccountStore:store}=api
  await store.init({})
  const add=async (auth,label='')=>{
    await store.prepareLogin()
    await store.accept(store.begin(auth),auth,label,auth.subject)
    store.finishLogin()
  }
  return {state,store,storage,add,...api}
}

const panelSource = readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets', import.meta.url), 'utf8')
function loginPanel(fixture) {
  const methods = ['loginContext', 'watchLogin', 'stopLogin', 'previous', 'closeWeb', 'endLogin'].map(name => {
    const head = panelSource.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
    assert.ok(head >= 0, name)
    return panelSource.slice(head, panelSource.indexOf('\n  }', head) + 4)
  })
  const code = 'class Panel {\n' + methods.join('\n') + '\n}'
  const panel = new Function('AccountStore', 'DriveLogin', 'Presence', 'providers', 'hostOf', 'needsPage', 'loginUrl', 'webview',
    stripTypeScriptTypes(code, { mode: 'transform' }) + '; return new Panel()')(
    fixture.store, fixture.DriveLogin, fixture.Presence, [{id:'quark', home:quark, hosts:['quark.cn']}],
      url=>new URL(url).hostname, ()=>false, (_,home)=>home, {WebviewController:class {}})
  const events = []
  return Object.assign(panel, {
    link:{ platform:'quark' }, web:true, accountPage:true, isolated:true, loginPage:false, stack:[],
    loginRetry:false, domain:'pan.quark.cn', nativeDrive:()=>true, terms:{bind(){}}, events,
    onPresence:(_,status)=>events.push(status), onCapacity(){}, accountInfo:()=>'', bindFavorites(){},
    capacity:()=>events.push('native'), restorePath:(_,path)=>events.push(path[0].name), resumeStack:[],
    controller:{ accessBackward:()=>false, backward:()=>events.push('back') },
    onClose:()=>events.push('close'), toast:message=>events.push(message)
  })
}

test('account-page close or system back cancels a pending account switch before the exit animation', async () => {
  for (const mode of ['close','back']) {
    const f = await setup()
    const {store,state,add} = f
    await add(login('quark','__pus=a; __puus=one','one'))
    const before = store.ownerId('quark')
    await store.prepareLogin()
    state.isolated.set(quark,'__pus=b; __puus=two')
    state.verifiedSubject = 'two'
    let release
    state.beforeSave = async () => {
      state.beforeSave = undefined
      await new Promise(resolve=>{ release=resolve })
    }
    const panel = loginPanel(f)
    panel.watchLogin()
    await flush()
    assert.equal(typeof release, 'function')
    if (mode==='back') assert.equal(panel.previous(false), false)
    else panel.closeWeb()
    panel.watchLogin() // a late page-end after X cannot open a second watcher
    release()
    await flush()
    assert.equal(store.ownerId('quark'), before)
    assert.equal((await store.list('quark')).length, 1)
    assert.deepEqual(panel.events, mode==='close' ? ['close'] : [])
    assert.equal(panel.login, undefined)
  }
})

test('web history still wins over pop, then a confirmed login returns to the native directory', async () => {
  for (const reauth of [false,true]) {
    const f = await setup()
    const {store,state,add} = f
    const panel = loginPanel(f)
    if (reauth) {
      await add(login('quark','__pus=a; __puus=one','one'))
      panel.resumeOwner = store.ownerId('quark')
      panel.resumeStack = [{id:'folder',name:'prior'}]
      await store.expire('quark')
    }
    await store.prepareLogin()
    panel.controller.accessBackward=()=>true
    panel.watchLogin()
    await flush()
    assert.equal(panel.previous(false), true)
    assert.deepEqual(panel.events, ['back'])
    state.isolated.set(quark,'__pus=b; __puus=two')
    state.verifiedSubject='one'
    await state.advance()
    assert.equal(panel.drive, true)
    assert.equal(panel.web, false)
    assert.deepEqual(panel.events, ['back', f.Presence.Active, reauth ? 'prior' : 'native'])
    assert.equal((await store.list('quark')).length, 1)
  }
})

test('back inside share login keeps its history, then cancelling resumes the share without a late sign-in', async () => {
  const f = await setup()
  const panel = loginPanel(f)
  panel.loginPage = true
  panel.accountPage = false
  panel.link.url = 'https://pan.quark.cn/s/example'
  panel.pendingDownload = [{ id: 'pending' }]
  panel.controller.accessBackward = () => true
  await f.store.prepareLogin()
  f.state.isolated.set(quark, '__pus=mock; __puus=one')
  let release
  f.state.root = () => new Promise(resolve => { release = resolve })
  panel.watchLogin()
  await flush()
  assert.equal(panel.previous(false), true)
  assert.equal(panel.loginPage, true)
  panel.controller.accessBackward = () => false
  assert.equal(panel.previous(false), true)
  assert.equal(panel.loginPage, false)
  assert.equal(panel.web, false)
  assert.deepEqual(panel.pendingDownload, [])
  release([])
  await flush()
  assert.deepEqual(panel.events, ['back'])
  assert.equal(f.store.ownerId('quark'), '')
})

test('a login timeout offers immediate retry without disabling automatic recovery or expiring the old account', async () => {
  for (const manual of [true,false]) {
    const f = await setup()
    const {store,state,add} = f
    await add(login('quark','__pus=a; __puus=one','one'))
    const original = store.ownerId('quark')
    await store.prepareLogin()
    state.isolated.set(quark,'__pus=b; __puus=two')
    state.verifiedSubject='two'
    state.error = manual ? '连接网盘失败，请检查操作结果后再试' : '请求超时'
    const panel = loginPanel(f)
    panel.watchLogin()
    await flush()
    assert.equal(panel.loginRetry, true)
    assert.equal(store.ownerId('quark'), original)
    assert.equal(store.expired('quark'), false)
    assert.deepEqual(panel.events, [])
    state.error = ''
    if (manual) { panel.login.retry(); await flush() }
    else await state.advance()
    assert.equal(state.connects, 2)
    assert.equal(panel.loginRetry, false)
    assert.equal(panel.web, false)
    assert.deepEqual(panel.events, [f.Presence.Active, 'native'])
  }
})

test('a note can be reset to the latest verified nickname without changing ownership, including duplicate names',async()=>{
  const {store,add,storage}=await setup()
  const a=login('quark','__pus=first; __puus=a','one')
  const b=login('quark','__pus=second; __puus=b','two')
  await add(a,'同名')
  const owner=store.ownerId('quark')
  await store.rename('quark',owner,'常用')
  await add(b,'更新')
  await add(login('quark','__pus=first; __puus=new','one'),'更新')
  const restart=await setup(storage)
  const watching=restart.store.watching('quark')
  let [first]=await restart.store.list('quark')
  assert.deepEqual([first.id,first.title,first.nickname],[owner,'常用','更新'])
  await restart.store.rename('quark',owner,'  ')
  const rows=await restart.store.list('quark')
  assert.deepEqual(rows.map(r=>r.title),['更新 (2)','更新'])
  assert.equal(watching(),true)
  assert.equal(restart.store.ownerId('quark'),owner)
  await restart.add(login('quark','__pus=first; __puus=latest','one'),'名称')
  assert.equal((await restart.store.list('quark'))[0].title,'名称')
})

test('legacy book labels survive re-login and clear only on explicit user action',async()=>{
  const {add,storage}=await setup()
  await add(login('quark','__pus=first; __puus=a','one'),'原备注')
  const legacy=JSON.parse(storage.get('quark'))
  delete legacy.entries[0].nickname
  delete legacy.entries[0].custom
  storage.set('quark',JSON.stringify(legacy))
  const restored=await setup(storage)
  await restored.add(login('quark','__pus=first; __puus=b','one'),'昵称')
  const [row]=await restored.store.list('quark')
  assert.deepEqual([row.title,row.nickname],['原备注','昵称'])
  await restored.store.rename('quark',row.id,'')
  assert.equal((await restored.store.list('quark'))[0].title,'昵称')
})

test('two accounts on one drive, another drive, restart, custom labels, scoped logout and no automatic identity fallback',async()=>{
  const {store,add,accountCookie,state,storage}=await setup()
  const first=login('quark','__pus=first; __puus=a')
  const second=login('quark','__pus=second; __puus=b')
  await add(first,'A')
  await add(login('uc','__pus=other; __puus=z'))
  await add(second,'B')
  assert.equal(await accountCookie(quark),second.access)
  await assert.rejects(accountCookie(quark, first.access),/变更/)
  await assert.rejects(accountCookie(quark+'other'),/来源/)
  await assert.rejects(accountCookie('https://drive-pc.quark.cn.invalid/1/clouddrive/'),/来源/)
  const rows=await store.list('quark')
  assert.deepEqual(rows.map(r=>[r.title,r.selected]),[['A',false],['B',true]])
  assert.doesNotMatch(JSON.stringify(rows),/__pu|device|access/)
  await store.select('quark',rows[0].id)
  assert.equal(await accountCookie(quark),first.access)
  await assert.rejects(store.rename('quark',rows[0].id,'B'))
  await store.rename('quark',rows[0].id,'work')
  assert.deepEqual(state.clears,['private','private','private'])
  const restart=await setup(storage)
  assert.equal(await restart.accountCookie(quark),first.access)
  await restart.store.forget('quark',rows[0].id)
  assert.equal(await restart.accountCookie(quark),'')
  assert.equal((await restart.store.list('quark'))[0].selected,false)
  assert.equal(await restart.accountCookie(uc),'__pus=other; __puus=z')
  assert.ok(!storage.get('quark').includes(first.access))
  await restart.store.select('quark',rows[1].id)
  assert.equal(await restart.accountCookie(quark),second.access)
  await restart.store.clear()
  assert.doesNotMatch(JSON.stringify([...storage.values()]),/__pus|device|work/)
  const afterLogout=await setup(storage)
  afterLogout.state.legacy.set(uc,'__pus=stale; __puus=stale')
  assert.equal(await afterLogout.accountCookie(uc),'')
  assert.equal(await restart.accountCookie(uc),'')
})

test('legacy session stays scoped and is not reactivated by a stale browser cookie after logout',async()=>{
  const {state,store,accountCookie,add}=await setup()
  state.legacy.set(quark,'tracking=unused; __puus=legacy; __pus=old; password=unused')
  assert.equal(await accountCookie(quark),'__pus=old; __puus=legacy')
  await add(login('quark','__pus=isolated; __puus=test'))
  assert.equal((await store.list('quark')).length,2)
  await store.forget('quark','web')
  assert.ok(state.writes.length>0)
  for (const entry of state.writes) {
    assert.match(new URL(entry.origin).host,/\.quark\.cn$/)
    assert.match(entry.data,/Max-Age=0/)
    assert.equal(entry.priv,false)
    assert.equal(entry.httpOnly,true)
  }
  const [current]=await store.list('quark')
  assert.ok(current.selected)
  await store.forget('quark',current.id)
  assert.equal(await accountCookie(quark),'')
  assert.deepEqual(await store.list('quark'),[])
})

test('stale transports cannot read a response or mutate after switching, session expiry is distinct from permission errors',async()=>{
  const {store,add,state,DriveTransport,DriveLogin}=await setup()
  const auth=login('pan123','token-A','a')
  await add(auth)
  const req=()=>({path:'/a',method:'GET',headers:{}})
  const old=new DriveTransport(store.active('pan123'))
  state.status=403
  await assert.rejects(old.send(req()),e=>!DriveLogin.expired(e))
  state.status=401
  await assert.rejects(old.send(req()),e=>DriveLogin.expired(e))
  state.status=200
  state.reply=()=>add(login('pan123','token-B','b'))
  await assert.rejects(old.send(req()),/变更/)
  await assert.rejects(old.send(req()),/变更/)
  assert.equal(state.calls.length,3)
  await store.expire('pan123')
  assert.equal(store.active('pan123'),undefined)
  assert.equal(store.expired('pan123'),true)
  await add(login('pan123','token-C','b'))
  assert.equal((await store.list('pan123')).length,2)
  assert.equal(store.active('pan123').access,'token-C')
})

test('profile hosts are bound to GET /v1/user/me, the exact session and the two supported drives',async()=>{
  for(const [platform,host] of [['pikpak','user.mypikpak.com'],['guangya','account.guangyapan.com']]){
    const {store,add,state,DriveTransport}=await setup()
    await add(login(platform,'active','owner'))
    const drive=new DriveTransport(store.active(platform))
    const req=()=>({path:'/v1/user/me',method:'GET',headers:{'Authorization':'Bearer active'}})
    await drive.send(req())
    assert.equal(state.calls[0].url.host,host)
    for(const overrides of [{method:'POST'},{path:'/v1/user/me?id=other'},{body:'{}'},{location:true},
      {headers:{Authorization:'Bearer stale'}},{headers:{Authorization:'Bearer active',Cookie:'unrelated'}}]){
      await assert.rejects(drive.send({...req(),...overrides}))
    }
    assert.equal(state.calls.length,1)
    await drive.send({...req(),path:'/v1/user/me/other'})
    assert.notEqual(state.calls[1].url.host,host)
  }
})

test('the additional mobile quota origin is reachable only for the two exact paths',async()=>{
  const {store,add,state,DriveTransport}=await setup()
  await add(login('c139','authorization=m'))
  const drive=new DriveTransport(store.active('c139'))
  for(const path of ['/user/disk/getPersonalDiskInfo','/user/disk/quota/detail','/user/disk/quota/detail?x=1','/user/disk/other']) {
    await drive.send({method:'POST',path,headers:{}})
  }
  assert.deepEqual(state.calls.map(r=>r.url.host),['user-njs.yun.139.com','user-njs.yun.139.com',
    'personal-kd-njs.yun.139.com','personal-kd-njs.yun.139.com'])
})

test('the mobile outlink mutation is exact, scoped to the logged-in owner and never replayed after a switch',async()=>{
  const {store,add,state,DriveTransport}=await setup()
  const access='authorization=synthetic'
  const path='/orchestration/personalCloud-rebuild/outlink/v1.0/getOutLink'
  await add(login('c139',access))
  const drive=new DriveTransport(store.active('c139'))
  const req=()=>({method:'POST',path,headers:{Cookie:access},body:'{}'})
  for(const patch of [{path:path+'?extra=1'},{path:path+'/file'},{method:'GET'},{body:undefined},
    {headers:{Cookie:'stale'}}]) await assert.rejects(drive.send({...req(),...patch}))
  assert.equal(state.calls.length,0)
  state.reply=()=>add(login('c139','authorization=other'))
  await assert.rejects(drive.send(req()),/变更/)
  await assert.rejects(drive.send(req()),/变更/)
  assert.equal(state.calls.length,1)
  assert.equal(state.calls[0].url.href,'https://yun.139.com'+path)
})

test('only an authenticated, consistent root can promote the incognito session and populate capacity',async()=>{
  const {state,store,DriveLogin,accountCookie,Presence}=await setup()
  state.legacy.set(quark,'__pus=old; __puus=old')
  await store.prepareLogin()
  state.isolated.set(quark,'__pus=new; __puus=new; junk=test')
  let result
  state.root=async a=>{
    assert.equal(await accountCookie(quark),'__pus=old; __puus=old')
    assert.equal(await accountCookie(quark,a.pinned),'__pus=new; __puus=new')
    return []
  }
  const watch=new DriveLogin()
  watch.start('quark',account=>{result=account},undefined,true)
  await flush()
  assert.ok(result && !result.closed)
  store.finishLogin()
  assert.equal(await accountCookie(quark,result.pinned),'__pus=new; __puus=new')
  assert.ok(state.reads.some(([_,privateMode])=>privateMode===true))
  const quota=[]
  const status=await DriveLogin.presence('quark',Presence.Off,(...args)=>quota.push(args))
  assert.equal(status,Presence.Active)
  assert.deepEqual(quota,[['quark',10,40]])
  state.error='网络异常'
  assert.equal(await DriveLogin.presence('quark',Presence.Check),Presence.Check)
  assert.equal(store.expired('quark'),false)
  state.error='登录已过期，请重新登录'
  assert.equal(await DriveLogin.presence('quark',Presence.Check),Presence.Check)
  assert.equal(store.expired('quark'),true)
  assert.equal(await accountCookie(quark),'')
})

test('manual refresh checks even active accounts, retains transient failures, persists expiry and revalidates the same identity',async()=>{
  const {store,storage,add,DriveLogin,state,Presence}=await setup()
  await add(login('xunlei','valid-A','A'),'original')
  await add(login('xunlei','valid-B','B'),'second')
  const first=await store.list('xunlei')
  const quotas=[]
  const refresh=(force=false)=>DriveLogin.presence('xunlei',Presence.Active,(...args)=>quotas.push(args),force)
  assert.equal(await refresh(),undefined)
  assert.equal(state.connects,0)
  state.capacity=async account=>{account.used=23;account.total=65}
  assert.equal(await refresh(true),Presence.Active)
  assert.deepEqual(quotas,[['xunlei',23,65]])
  state.capacity=async()=>{throw Error('暂时无法访问')}
  assert.equal(await refresh(true),undefined)
  assert.equal(store.active('xunlei').access,'valid-B')
  state.capacity=async()=>{throw Error('登录已过期，请重新登录')}
  assert.equal(await refresh(true),Presence.Check)
  assert.equal(store.expired('xunlei'),true)
  assert.equal(store.active('xunlei'),undefined)
  assert.equal(quotas.length,1)
  const resumed=await setup(storage)
  assert.equal(resumed.store.expired('xunlei'),true)
  assert.equal(await resumed.DriveLogin.presence('xunlei',Presence.Check,undefined,true),Presence.Check)
  assert.equal(resumed.state.connects,0)
  await resumed.add(login('xunlei','fresh-B','B'))
  assert.deepEqual(await resumed.store.list('xunlei'),first)
  assert.equal(resumed.store.active('xunlei').access,'fresh-B')
  await resumed.store.select('xunlei',first[0].id)
  assert.equal(resumed.store.active('xunlei').access,'valid-A')
})

test('late quota replies and expired events cannot update the new active account, including legacy browser changes',async()=>{
  for (const expired of [true,false]) {
    for (const legacy of [true,false]) {
      const {store,state,DriveLogin,Presence,add,accountCookie}=await setup()
      const a='__pus=first; __puus=test'
      const b='__pus=second; __puus=next'
      if(legacy) state.legacy.set(quark,a)
      else await add(login('quark',a))
      state.connect=async()=>{
        if(legacy) state.legacy.set(quark,b)
        else await add(login('quark',b))
        if(expired) throw Error('登录已过期，请重新登录')
      }
      const values=[]
      const result=await DriveLogin.presence('quark',Presence.Active,(...args)=>values.push(args),true)
      assert.equal(result,legacy?Presence.Check:undefined)
      assert.equal(await accountCookie(quark),b)
      assert.equal(store.expired('quark'),false)
      assert.deepEqual(values,[])
      assert.equal(state.connects,1)
    }
  }
})

test('only committed expiry or removal revokes the exact owner, even when another account is selected',async()=>{
  const {store,state,add}=await setup()
  const events=[]
  store.onRevoked(()=>events.push('old'))
  store.onRevoked((platform,id)=>events.push([platform,id,store.ownerAvailable(platform,id)]))
  state.legacy.set(quark,'__pus=old; __puus=test')
  assert.equal(store.ownerId('quark'),'')
  assert.equal(store.ownerAvailable('quark','web'),false)
  await store.expire('quark')
  await store.forget('quark','web')
  await add(login('quark','__pus=first; __puus=a','A'),'First')
  const first=store.ownerId('quark')
  await add(login('quark','__pus=second; __puus=b','B'),'Second')
  const second=store.ownerId('quark')
  assert.equal(store.ownerAvailable('quark',first),true)
  assert.equal(store.ownerAvailable('quark',second),true)
  assert.equal(store.ownerAvailable('uc',first),false)
  assert.equal(store.ownerAvailable('quark',''),false)
  assert.deepEqual(events,[])
  state.beforeSave=async()=>{throw Error('failed')}
  await assert.rejects(store.expire('quark'))
  await assert.rejects(store.forget('quark',first))
  await assert.rejects(store.clear())
  assert.equal(store.ownerId('quark'),second)
  assert.deepEqual(events,[])
  state.beforeSave=undefined
  await store.forget('quark',first)
  await store.expire('quark')
  await store.expire('quark')
  assert.equal(store.ownerId('quark'),'')
  assert.equal(store.ownerTitle('quark',first),'')
  assert.equal(store.ownerTitle('quark',second),'Second')
  assert.deepEqual(events,[['quark',first,false],['quark',second,false]])
  await add(login('quark','__pus=refreshed; __puus=b','B'))
  assert.equal(store.ownerAvailable('quark',second),true)
  await store.clear()
  assert.deepEqual(events.at(-1),['','',false])
  assert.equal(store.ownerAvailable('quark',second),false)
  assert.equal(store.ownerTitle('quark',second),'')
})

test('a Wopan protocol hint survives a cold start but cannot claim a previous owner',async()=>{
  const {store,storage}=await setup()
  const addHint=async access=>{
    await store.prepareLogin()
    const auth=login('wopan',access,'fixture-phone')
    await store.accept(store.begin(auth),auth,'未验证','')
    store.finishLogin()
  }
  await addHint('one')
  const first=store.ownerId('wopan')
  const restored=await setup(storage)
  assert.equal(restored.store.active('wopan').subject,'')
  assert.equal(restored.store.active('wopan').quotaUser,'fixture-phone')
  await store.expire('wopan')
  assert.doesNotMatch(storage.get('wopan'),/fixture-phone/)
  await addHint('two')
  assert.notEqual(store.ownerId('wopan'),first)
})

test('a new login without a subject never inherits an expired profile or its alias',async()=>{
  const {store,add,accountCookie,storage}=await setup()
  const old=login('quark','__pus=old; __puus=a')
  await add(old,'Original')
  const [row]=await store.list('quark')
  await store.expire('quark')
  assert.doesNotMatch(storage.get('quark'),/__pus|test-device/)
  await add(login('quark','__pus=new; __puus=b'))
  const [expired,live]=await store.list('quark')
  assert.equal(expired.id,row.id)
  assert.equal(expired.expired,true)
  assert.ok(live.selected && live.id!==row.id && live.title!=='Original')
  await store.forget('quark',row.id)
  assert.equal(await accountCookie(quark),'__pus=new; __puus=b')
})

test('targeted re-login replaces only the verified local owner, preserving its label and other profiles', async()=>{
  for(const expired of [false,true]) {
    const {store,add,state,DriveLogin}=await setup()
    await add(login('quark','__pus=a; __puus=old','one'),'Work')
    const target=store.ownerId('quark')
    if (expired) await store.expire('quark')
    await add(login('quark','__pus=b; __puus=other','two'),'Personal')
    const original=store.ownerId('quark')
    const watching=store.watching('quark')
    await store.prepareLogin('quark',target)
    assert.equal(store.ownerId('quark'),original)
    assert.equal(watching(),true)
    state.isolated.set(quark,'__pus=c; __puus=new')
    state.verifiedSubject='one'
    let opened=0
    new DriveLogin().start('quark',()=>opened++,undefined,true)
    await flush()
    assert.equal(opened,1)
    assert.equal(store.ownerId('quark'),target)
    assert.equal(store.active('quark').access,'__pus=c; __puus=new')
    assert.equal(watching(),false)
    assert.deepEqual((await store.list('quark')).map(x=>[x.id,x.title,x.expired]),
      [[target,'Work',false],[original,'Personal',false]])
    await store.select('quark',original)
    assert.equal(store.active('quark').access,'__pus=b; __puus=other')
  }
})

test('the isolated panel keeps the chosen owner across a profile outage and a subsequent wrong sign-in', async()=>{
  const f=await setup()
  const {store,state,add}=f
  await add(login('quark','__pus=first; __puus=old','first'))
  const id=store.ownerId('quark')
  await add(login('quark','__pus=second; __puus=other','second'))
  const current=store.watching('quark')
  const panel=loginPanel(f)
  panel.reloginId=id
  assert.equal(await panel.loginContext(false),true)
  state.isolated.set(quark,'__pus=wrong; __puus=incoming')
  state.profileError='请求超时'
  panel.watchLogin()
  await flush()
  assert.match(panel.events[0],/无法核验/)
  state.profileError=''
  state.verifiedSubject='second'
  await state.advance()
  assert.match(panel.events[1],/账号不符/)
  await state.advance()
  assert.equal(state.connects,2)
  assert.equal(panel.web,true)
  assert.equal(panel.loginRetry,true)
  assert.equal(current(),true)
  state.isolated.set(quark,'__pus=first; __puus=updated')
  state.verifiedSubject='first'
  await state.advance(1600)
  assert.equal(panel.web,false)
  assert.equal(panel.reloginId,'')
  assert.equal(store.ownerId('quark'),id)
  assert.equal(store.active('quark').access,'__pus=first; __puus=updated')
})

test('a page token cannot contradict the verified subject or reuse another local authorization',async()=>{
  const {store,state,add,DriveLogin}=await setup()
  await add(login('pan123','first','first'))
  const id=store.ownerId('pan123')
  await add(login('pan123','second','second'))
  const current=store.watching('pan123')
  await store.prepareLogin('pan123',id)
  let incoming=login('pan123','new','second')
  state.verifiedSubject='first'
  let accepted=0
  new DriveLogin().start('pan123',()=>accepted++,async()=>({...incoming}),true)
  await flush()
  assert.equal(accepted,0)
  incoming=login('pan123','second','first')
  await state.advance()
  assert.equal(accepted,0)
  assert.equal(current(),true)
  incoming=login('pan123','new','first')
  await state.advance()
  assert.equal(accepted,1)
  assert.equal(store.ownerId('pan123'),id)
  assert.equal(store.active('pan123').access,'new')
})

test('wrong or unknown identities never select, add, or overwrite a profile during targeted re-login', async()=>{
  for (const identity of ['two','new','','unknown','offline']) {
    const {store,add,state,storage,DriveLogin}=await setup()
    await add(login('quark','__pus=a; __puus=one','one'),'Work')
    const target=store.ownerId('quark')
    await add(login('quark','__pus=b; __puus=two','two'),'Personal')
    const original=store.ownerId('quark')
    const watch=store.watching('quark')
    const before=storage.get('quark')
    await store.prepareLogin('quark',target)
    state.isolated.set(quark,'__pus=c; __puus=wrong')
    if(identity==='offline') state.profileError='请求超时'
    else state.verifiedSubject=identity
    const loginPage=new DriveLogin()
    const warnings=[]
    let opened=0
    loginPage.start('quark',()=>opened++,undefined,true,(available,reason)=>{
      if(available&&reason) warnings.push(reason)
    })
    await flush()
    assert.equal(opened,0,identity)
    assert.equal(store.ownerId('quark'),original)
    assert.equal(watch(),true)
    assert.equal(storage.get('quark'),before)
    assert.equal(warnings.length,1)
    assert.doesNotMatch(warnings[0],/wrong|cookie|__pus|two|new|Work|Personal/i)
    state.profileError=''
    state.verifiedSubject='one'
    state.isolated.set(quark,'__pus=d; __puus=right')
    await state.advance()
    assert.equal(opened,1)
    assert.equal(store.ownerId('quark'),target)
  }
})

test('targeted re-login does not bind a legacy profile, a target without proof, or a removed or changed account',async()=>{
  const {store,add}=await setup()
  await add(login('quark','__pus=a; __puus=one',''),'Unverified')
  const unknown=store.ownerId('quark')
  for (const id of ['web',unknown,'unavailable']) {
    await assert.rejects(store.prepareLogin('quark',id))
    assert.equal(store.ownerId('quark'),unknown)
  }
  await add(login('quark','__pus=b; __puus=two','two'),'Work')
  const target=store.ownerId('quark')
  await store.prepareLogin('quark',target)
  assert.throws(()=>store.begin(login('uc','__pus=b; __puus=two','two')))
  await store.select('quark',unknown)
  assert.throws(()=>store.begin(login('quark','__pus=b; __puus=new','two')))
  await store.prepareLogin('quark',target)
  await store.forget('quark',target)
  assert.throws(()=>store.begin(login('quark','__pus=b; __puus=new','two')))
  assert.equal(store.ownerId('quark'),unknown)
})

test('return during a pending re-login rolls back authorization without invalidating existing transfers', async()=>{
  const {store,add,state,storage}=await setup()
  await add(login('quark','__pus=a; __puus=old','one'),'Work')
  const target=store.ownerId('quark')
  const current=store.active('quark')
  const before=storage.get('quark')
  const wait=Promise.withResolvers()
  state.beforeSave=async()=>{state.beforeSave=undefined;await wait.promise}
  await store.prepareLogin('quark',target)
  const auth=login('quark','__pus=b; __puus=new','one')
  const accepting=store.accept(store.begin(auth),auth,'new','one')
  await flush()
  store.finishLogin()
  wait.resolve()
  await assert.rejects(accepting)
  assert.equal(store.valid(current),true)
  assert.equal(store.ownerId('quark'),target)
  assert.equal(storage.get('quark'),before)
  await add(login('quark','__pus=c; __puus=another','two'),'Personal')
  assert.notEqual(store.ownerId('quark'),target)
})

test('an account switch cancels a pending private login before it can replace the new selection',async()=>{
  const {store,add,accountCookie,storage}=await setup()
  const a=login('quark','__pus=A; __puus=initial')
  const b=login('quark','__pus=B; __puus=next')
  const c=login('quark','__pus=C; __puus=pending')
  await add(a)
  await add(b)
  const [first]=await store.list('quark')
  await store.prepareLogin()
  const req=store.begin(c)
  assert.equal(await accountCookie(quark,c.access),c.access)
  await store.select('quark',first.id)
  assert.equal(store.valid(c),false)
  await assert.rejects(accountCookie(quark,c.access))
  await assert.rejects(store.accept(req,c,'stale',''))
  assert.equal((await store.list('quark')).length,2)
  assert.equal(await accountCookie(quark),a.access)
  assert.equal(await (await setup(storage)).accountCookie(quark),a.access)
})

test('an idle private login watcher cannot switch back after a user changes their selection',async()=>{
  const {state,store,add,DriveLogin,accountCookie}=await setup()
  const account=login('quark','__pus=A; __puus=initial')
  await add(account)
  await add(login('quark','__pus=B; __puus=next'))
  const [first]=await store.list('quark')
  await store.prepareLogin()
  const watch=new DriveLogin()
  let opened=false
  watch.start('quark',()=>{opened=true},undefined,true)
  await flush()
  await store.select('quark',first.id)
  state.isolated.set(quark,'__pus=stale; __puus=late')
  state.tick()
  await flush()
  watch.stop()
  assert.equal(opened,false)
  assert.equal(await accountCookie(quark),account.access)
})

test('opening another private sign-in page invalidates the previous poller even on the same provider',async()=>{
  const {state,store,DriveLogin,accountCookie}=await setup()
  await store.prepareLogin()
  const old=new DriveLogin()
  let opened=false
  old.start('quark',()=>{opened=true},undefined,true)
  await flush()
  await store.prepareLogin()
  state.isolated.set(quark,'__pus=another; __puus=private')
  state.tick()
  await flush()
  old.stop()
  assert.equal(opened,false)
  assert.equal(state.connects,0)
  assert.equal(await accountCookie(quark),'')
})

test('conflicting identity claims never merge two saved account profiles',async()=>{
  const {store,add,storage}=await setup()
  await add(login('aliyun','A','alice'),'Home')
  await add(login('aliyun','B','bob'),'Work')
  const before=await store.list('aliyun')
  await assert.rejects(add(login('aliyun','A','bob')))
  const restored=await setup(storage)
  assert.deepEqual(await restored.store.list('aliyun'),before)
  assert.equal(restored.store.active('aliyun').access,'B')
  await restored.store.select('aliyun',before[0].id)
  assert.equal(restored.store.active('aliyun').subject,'alice')
})

test('the same rejected identity stops requesting the root; manual retry can recover the original account',async()=>{
  const {state,store,DriveLogin,add}=await setup()
  const saved=login('quark','__pus=first; __puus=a','123')
  await add(saved,'Existing')
  const owner=store.ownerId('quark')
  await store.prepareLogin()
  state.isolated.set(quark,saved.access)
  const changes=[]
  let accepted=0
  const watch=new DriveLogin()
  watch.start('quark',()=>accepted++,undefined,true,blocked=>changes.push(blocked))
  await flush()
  for(let i=0;i<6;i++)await state.advance()
  assert.equal(state.connects,3)
  assert.deepEqual(changes,[true])
  assert.equal(accepted,0)
  assert.equal((await store.list('quark')).length,1)
  assert.equal(store.ownerId('quark'),owner)
  state.verifiedSubject='123'
  watch.retry()
  await flush()
  assert.deepEqual(changes,[true,false])
  assert.equal(state.connects,4)
  assert.equal(accepted,1)
  assert.equal(store.ownerId('quark'),owner)
  watch.retry()
  await state.advance()
  assert.equal(state.connects,4)
})

test('expired cookie polling pauses only that credential, then follows a new login in the same page',async()=>{
  const {state,store,DriveLogin}=await setup()
  await store.prepareLogin()
  state.isolated.set(quark,'__pus=old; __puus=one')
  state.error='登录已过期，请重新登录'
  const changes=[]
  let accepted=0
  const watch=new DriveLogin()
  watch.start('quark',()=>accepted++,undefined,true,blocked=>changes.push(blocked))
  await flush()
  await state.advance(1600)
  assert.equal(state.connects,1)
  await state.advance()
  await state.advance()
  assert.deepEqual(changes,[true])
  const reads=state.reads.length
  await state.advance()
  assert.equal(state.connects,3)
  assert.ok(state.reads.length>reads)
  assert.equal(store.active('quark'),undefined)
  state.error=''
  state.isolated.set(quark,'__pus=fresh; __puus=two')
  state.verifiedSubject='234'
  await state.advance(1600)
  assert.equal(accepted,1)
  assert.equal(store.active('quark').subject,'234')
  assert.deepEqual(changes,[true,false])
})

test('page-based rejection never blesses conflicting subjects; a changed credential may be checked',async()=>{
  const {state,store,DriveLogin}=await setup()
  await store.prepareLogin()
  let profile=login('xunlei','first','A')
  state.verifiedSubject='B'
  const changes=[]
  const watch=new DriveLogin()
  let accepted=0
  watch.start('xunlei',()=>accepted++,async()=>({...profile}),true,flag=>changes.push(flag))
  await flush()
  for(let i=0;i<5;i++)await state.advance()
  assert.equal(state.connects,3)
  assert.deepEqual(changes,[true])
  assert.equal(store.active('xunlei'),undefined)
  profile=login('xunlei','second','B')
  await state.advance(1600)
  assert.equal(accepted,1)
  assert.equal(store.active('xunlei').subject,'B')
  assert.deepEqual(changes,[true,false])
})

test('incomplete cookies, transport failures and temporary identity outages can recover without unlocking the page',async()=>{
  const {state,store,DriveLogin,add}=await setup()
  const auth=login('quark','__pus=first; __puus=a','known')
  await add(auth)
  const owner=store.ownerId('quark')
  await store.prepareLogin()
  state.isolated.set(quark,'__pus=first')
  let accepted=0
  const changes=[]
  const watch=new DriveLogin()
  watch.start('quark',()=>accepted++,undefined,true,flag=>changes.push(flag))
  for(let i=0;i<4;i++)await state.advance()
  assert.equal(state.connects,0)
  state.isolated.set(quark,auth.access)
  for(const error of ['登录已过期，请重新登录','登录已过期，请重新登录','请求超时','登录已过期，请重新登录','请求过于频繁','服务不可用']){
    state.error=error
    await state.advance()
    if (error==='请求超时') assert.deepEqual(changes, [true])
  }
  state.error=''
  state.profileError='请求超时'
  for(let i=0;i<4;i++)await state.advance()
  // The timeout exposes retry. The next automatic check still runs and
  // no combination of unrelated failures consumes the denial budget.
  assert.deepEqual(changes,[true,false])
  assert.equal(state.connects, 10)
  assert.equal(accepted,0)
  state.profileError=''
  state.verifiedSubject='known'
  await state.advance()
  assert.equal(accepted,1)
  assert.equal(store.ownerId('quark'),owner)
})

test('stopping a blocked watcher clears the retry action and a replacement page starts independently',async()=>{
  const {state,store,DriveLogin}=await setup()
  await store.prepareLogin()
  state.isolated.set(quark,'__pus=same; __puus=one')
  state.error='登录已过期，请重新登录'
  const changes=[]
  const first=new DriveLogin()
  let accepted=0
  first.start('quark',()=>accepted++,undefined,true,flag=>changes.push(flag))
  await flush()
  for(let i=0;i<4;i++)await state.advance()
  first.stop()
  first.retry()
  await state.advance()
  assert.equal(state.connects,3)
  assert.deepEqual(changes,[true,false])
  state.error=''
  state.verifiedSubject='known'
  const fresh=new DriveLogin()
  fresh.start('quark',()=>accepted++,undefined,true,flag=>changes.push(flag))
  await flush()
  assert.equal(accepted,1)
  assert.equal(state.connects,4)
})

test('closing while a login is being committed rolls back that login; a failed encrypted write keeps the old identity',async()=>{
  const {state,add,store,storage,accountCookie}=await setup()
  const old=login('quark','__pus=first; __puus=a')
  await add(old)
  const next=login('quark','__pus=second; __puus=b')
  state.beforeSave=async()=>{state.beforeSave=undefined;store.finishLogin()}
  await assert.rejects(add(next))
  assert.equal(await accountCookie(quark),old.access)
  assert.equal(await (await setup(storage)).accountCookie(quark),old.access)
  state.beforeSave=async()=>{throw new Error('write failed')}
  await assert.rejects(add(next))
  assert.equal(await accountCookie(quark),old.access)
})

test('account notes and removing a different profile keep in-flight transfers and adapters valid',async()=>{
  const {store,add,accountCookie}=await setup()
  await add(login('quark','__pus=A; __puus=A'),'A')
  const a=store.ownerId('quark')
  await add(login('quark','__pus=B; __puus=B'),'B')
  const b=store.ownerId('quark')
  const session=store.active('quark')
  const valid=store.watching('quark')
  for(const edit of [()=>store.rename('quark',b,'Personal'),()=>store.rename('quark',a,'Old'),()=>store.forget('quark',a)]){
    await edit()
    assert.equal(store.valid(session),true)
    assert.equal(valid(),true)
    assert.equal(await accountCookie(quark,session.access),session.access)
    assert.equal(store.ownerId('quark'),b)
  }
  await store.expire('quark')
  assert.equal(valid(),false)
  assert.equal(store.valid(session),false)
})

test('switching away then returning must not restore permission to an earlier pending request',async()=>{
  const {store,add}=await setup()
  await add(login('quark','__pus=A; __puus=A'),'A')
  const a=store.ownerId('quark')
  await add(login('quark','__pus=B; __puus=B'),'B')
  const b=store.ownerId('quark')
  const session=store.active('quark')
  const valid=store.watching('quark')
  await store.select('quark',a)
  await store.select('quark',b)
  assert.equal(valid(),false)
  assert.equal(store.valid(session),false)
  assert.equal(store.valid(store.active('quark')),true)
  const after=store.watching('quark')
  await store.clear()
  assert.equal(after(),false)
})

test('a legacy browser download has a revocable local ID, distinct from a file favorite owner',async()=>{
  const {store,storage,state,add}=await setup()
  state.legacy.set(quark,'__pus=old; __puus=test')
  const valid=store.watching('quark')
  const [a,b]=await Promise.all([store.downloadOwner('quark'),store.downloadOwner('quark')])
  assert.match(a,/^[a-f0-9-]{36}$/)
  assert.equal(b,a)
  assert.equal(valid(),true)
  assert.equal(store.ownerId('quark'),'')
  assert.equal(store.favorites('quark'),undefined)
  assert.equal(store.downloadId('quark'),a)
  assert.equal(store.ownerTitle('quark',a),'原网页登录账号')
  assert.doesNotMatch(storage.get('quark'), /__pus|__puus/)
  const restart=await setup(storage)
  const events=[]
  restart.store.onRevoked((p,id)=>events.push([p,id]))
  assert.equal(restart.store.ownerAvailable('quark',a),true)
  await restart.add(login('quark','__pus=new; __puus=two'),'Other')
  assert.notEqual(restart.store.downloadId('quark'),a)
  const other=restart.store.watching('quark')
  await restart.store.forget('quark','web')
  assert.equal(other(),true)
  assert.equal(restart.store.ownerAvailable('quark',a),false)
  assert.deepEqual(events,[['quark',a]])
  assert.ok(restart.store.ownerId('quark'))
})

test('expiring or clearing the legacy session revokes its old ticket even after restart',async()=>{
  for(const action of ['expire','clear','forget']){
    const {store,storage}=await setup()
    const id=await store.downloadOwner('quark')
    await store[action]('quark','web')
    const next=await setup(storage)
    assert.equal(next.store.ownerAvailable('quark',id),false)
    await assert.rejects(next.store.downloadOwner('quark'),/登录/)
  }
})
