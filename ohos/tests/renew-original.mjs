// Only synthetic listings and expired links. No actual file or credential.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
const code=['core/Providers.ts','media/MediaFormat.ts','core/Links.ts','cloud/Capabilities.ts','cloud/ContentLinks.ts','cloud/Files.ts',
  'cloud/AccountCookies.ets','cloud/Original.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const build=new Function('ShareSession','AccountStore','DriveLogin','accountCookie','setInterval','clearInterval','driveLength',
  stripTypeScriptTypes(code,{mode:'transform'})+'; return {mediaRefresh,originalFile,downloadRefresh}')

const file={id:'123',name:'sample.mp4',folder:false,bytes:42,modified:90,contentRevision:'1',
  grant:'stable',download:'https://old.invalid/not-reused'}
const folder={id:'abc',name:'folder',folder:true,bytes:0,download:''}
const link={url:'https://pan.quark.cn/s/example',platform:'quark',code:''}
function fixture(){
  const s={active:true,current:true,calls:[],next:{...file,grant:'new',download:'https://cdn.invalid/next'}}
  class Session {
    constructor(){s.calls.push('start')}
    async list(parent,path){
      s.calls.push('list:'+parent)
      assert.equal(path.length,parent?1:0)
      if(!parent)return [s.ancestor??folder]
      s.duringList?.()
      return s.rows??[s.next]
    }
    async listAfterLogin(parent,path){s.calls.push('account');return this.list(parent,path)}
    async prepareDownload(parent,items,auth,path){
      s.calls.push('prepare')
      assert.equal(path[0].id,parent)
      assert.equal(items[0].grant,'new')
      s.duringPrepare?.()
      return s.prepared??items
    }
    async direct(row){
      s.calls.push('direct')
      assert.equal(row.download,s.next.download)
      s.duringDirect?.()
      return {url:row.download,headers:{Authorization:'replacement'}}
    }
    cancel(){s.calls.push('cancel')}
  }
  const {mediaRefresh}=build(Session)
  s.renew=(drive,platform='quark',row=file)=>mediaRefresh({...link,platform},row,[folder],drive,true,()=>s.active)
  s.valid=()=>s.current
  return s
}

test('a media retry reopens the authenticated share and replaces the entire request ticket',async()=>{
  const s=fixture()
  const selected={...file}, retry=s.renew(undefined,'quark',selected)
  selected.id='mutated'
  const ticket=await retry(s.valid)
  assert.deepEqual(ticket,{url:s.next.download,bytes:42,headers:{Authorization:'replacement'}})
  assert.deepEqual(s.calls,['start','account','list:','list:abc','prepare','direct','cancel'])
  assert.equal(JSON.stringify(ticket).includes('old.invalid'),false)
})

test('retry fails closed on removed ancestors, changed content, revoked downloads and late account changes',async()=>{
  for(const mode of ['ancestor','removed','renamed','modified','revision','restricted','count','cancel','switch','late','stale']){
    const s=fixture()
    if(mode==='ancestor')s.ancestor={...folder,id:'other'}
    if(mode==='removed')s.rows=[]
    if(mode==='renamed')s.next.name='different.mp4'
    if(mode==='modified')s.next.modified++
    if(mode==='revision')s.next.contentRevision='2'
    if(mode==='restricted')s.prepared=[{...s.next,downloadBlocked:true}]
    if(mode==='count')s.rows=[s.next,s.next]
    if(mode==='cancel')s.duringList=()=>s.current=false
    if(mode==='switch')s.duringPrepare=()=>s.active=false
    if(mode==='late')s.duringDirect=()=>s.current=false
    if(mode==='stale')s.active=false
    await assert.rejects(s.renew()(s.valid),/变化|变更/,mode)
    assert.equal(s.calls.includes('direct'),mode==='late')
    if(mode==='stale')assert.equal(s.calls.length,0)
    else assert.equal(s.calls.at(-1),'cancel')
  }
})

test('a fresh Baidu original needs the same fs_id at the original path and the new origin headers',async()=>{
  for(const grant of ['stable','replacement']){
    const s=fixture()
    const drive={
      async list(parent){assert.equal(parent,folder.id);return [{...s.next,grant}]},
      async direct(row){s.calls.push('personal');return {url:row.download,headers:{Origin:new URL(row.download).origin}}}
    }
    const retry=s.renew(drive,'baidu')
    if(grant==='stable'){
      assert.deepEqual(await retry(s.valid),{url:s.next.download,headers:{Origin:'https://cdn.invalid'},bytes:42})
      assert.deepEqual(s.calls,['start','personal','cancel'])
    }else{
      await assert.rejects(retry(s.valid),/变化/)
      assert.deepEqual(s.calls,['start','cancel'])
    }
  }
})

function download({platform='quark', personal=false, account=true, selected=file, path=[folder]}={}) {
  const local = account ? 'saved-a' : ''
  const state = {calls:[], local, generation:1, owner:local, current:true, logged:account, cookie:'',
    route:{...link,platform,code:'abcd',name:'share',label:'cloud'}, selected:{...selected}, path:path.map(d=>({...d})),
    source:{url:'https://cdn.quark.cn/fresh',headers:account ? {Cookie:'replacement'} : {}},
    rows:new Map(), valid:()=>state.current}
  const record=name=>{
    state.calls.push(name)
    if (state.until===name) state.during()
  }
  const store={
    watching:()=>{const generation=state.generation;return ()=>generation===state.generation},
    downloadId:()=>state.local,ownerId:()=>state.owner,
    legacy:()=>!state.owner, knownWeb:()=>false,expired:()=>!!state.expired
  }
  let next=personal ? path[0]?.space ? '@spaces':'0' : ''
  for(const item of path) {state.rows.set(next,[{...item}]);next=item.id}
  state.parent=next
  state.fresh={...selected,download:state.source.url}
  if (platform!=='baidu') state.fresh.grant='fresh-grant'
  state.rows.set(next,[state.fresh])
  class Share {
    constructor(link){state.seenLink=link}
    async list(parent,parents){record('list:'+parent);await state.wait;return state.rows.get(parent)}
    async listAfterLogin(parent,parents){record('account');return this.list(parent,parents)}
    async prepareDownload(parent,items,auth,parents,guestOnly){
      state.guestOnly=guestOnly
      record('prepare')
      assert.equal(parent,next)
      assert.deepEqual(parents.map(d=>d.id),path.map(d=>d.id))
      assert.equal(auth,account)
      assert.equal(items[0],state.fresh)
      return state.prepared??items
    }
    usesAccount(){return state.logged}
    async direct(row){record('direct');assert.equal(row.download,state.source.url);return state.source}
    publicDownload(row){record('public');return state.source}
    async pan123Download(row){return this.publicDownload(row)}
    cancel(){record('cancel')}
  }
  class Drive {
    async connect(_quota,space){state.space=space;record('connect')}
    readWorkspace(){return state.reopened??state.space}
    async list(parent){record('list:'+parent);await state.wait;return state.rows.get(parent)}
    async direct(row){record('direct');assert.equal(row,state.fresh);return state.source}
    async download(row,fast,current,create){
      record('reuse')
      assert.equal(row,state.fresh)
      assert.ok(current() && fast)
      assert.equal(create,false)
      return state.source
    }
    close(){record('close')}
  }
  const login={async open(p){record('open');assert.equal(p,platform);await state.opening;return state.noLogin ? undefined:new Drive()}}
  const {downloadRefresh}=build(Share,store,login,async()=>{state.browserReads=(state.browserReads??0)+1;return state.cookie},
    cb=>{state.poll=cb;return 1},()=>{state.poll=undefined},async(url,headers,wifi,current)=>{
      record('length');assert.equal(current(),true);assert.equal(wifi,true);assert.equal(url,state.source.url)
      return state.length
    })
  state.create=(owner=local,auth=account&&!personal,measured,fast=false)=>downloadRefresh(state.route,state.selected,state.path,personal,auth,owner,'',false,fast,measured)
  return state
}

test('Quark renewal reuses only an allowed existing self message and reports the actual ticket route',async()=>{
  for(const mode of ['fast','miss','direct','disabled']){
    const s=download({personal:true})
    if(mode==='fast')s.source.fast=true
    const renew=s.create(undefined,undefined,undefined,mode!=='direct')
    const ticket=await renew(s.valid,undefined,mode!=='disabled')
    assert.equal(ticket.fast===true,mode==='fast',mode)
    assert.equal(s.calls.includes('reuse'),['fast','miss'].includes(mode),mode)
    assert.equal(s.calls.includes('direct'),['direct','disabled'].includes(mode),mode)
  }
})

test('download renewal snapshots the original share and path and never replays expired grants',async()=>{
  const s=download()
  const retry=s.create()
  s.route.url='https://else.invalid/'
  s.route.code='other'
  s.selected.id='other'
  s.path[0].id='other'
  assert.deepEqual(await retry(s.valid),{...s.source,bytes:file.bytes})
  assert.equal(s.seenLink.url,link.url)
  assert.equal(s.seenLink.code,'abcd')
  assert.deepEqual(s.calls,['account','list:','list:abc','prepare','direct','cancel'])
  assert.deepEqual(JSON.stringify({retry}),'{}')
})

test('personal downloads get a new scoped drive, verify every ancestor, and always close it',async()=>{
  const space={...folder,id:'library:root',space:true,spaceId:'library:root'}
  const child={...folder,id:'library:dir',spaceId:space.id}
  const selected={...file,id:'library:f',spaceId:space.id}
  const s=download({platform:'aliyun',personal:true,selected,path:[space,child]})
  const retry=s.create()
  for(let i=0;i<2;i++) {
    s.calls=[]
    assert.deepEqual(await retry(s.valid),{...s.source,bytes:file.bytes})
    assert.deepEqual(s.calls.filter(c=>c!=='cancel'),['open','connect','list:@spaces','list:library:root','list:library:dir','direct','close'])
  }
  for(const at of ['open','connect','list:@spaces','list:library:root','list:library:dir','direct']){
    const item=download({platform:'aliyun',personal:true,selected,path:[space,child]})
    item.until=at
    item.during=()=>item.current=false
    await assert.rejects(item.create()(item.valid))
    assert.equal(item.calls.at(-1),'close')
    assert.equal(item.calls.includes('direct'),at==='direct')
  }
})

test('only stable exact originals from the same account generation can be refreshed',async()=>{
  for(const change of [{bytes:0},{bytes:42.5},{bytes:Number.MAX_SAFE_INTEGER+1},{id:''},{id:'../file'},
    {id:'/reused/path'},{id:'0'},{id:33},{name:undefined},{downloadBlocked:true},{folder:true},{exactBytes:false},
    {space:true},{md5:'not-a-hash'}]){
    const s=download({selected:{...file,...change}})
    assert.equal(s.create(),undefined,JSON.stringify(change))
  }
  const uncertain=download({selected:{...file,modified:undefined,contentRevision:undefined}})
  assert.equal(typeof uncertain.create(),'function')
  for (const platform of ['github','direct','unsupported']) assert.equal(download({platform}).create(),undefined)
  assert.equal(download({personal:true,account:false}).create(),undefined)
  assert.equal(download().create('other'),undefined)
  assert.equal(download().create('',true),undefined)
  assert.equal(download().create('saved-a',false),undefined)
  const legacy=download({personal:true})
  legacy.owner=''
  assert.equal(legacy.create(),undefined)
  const moved=download({personal:true})
  const attempt=moved.create()
  moved.generation+=2
  await assert.rejects(attempt(moved.valid))
  assert.deepEqual(moved.calls,[])
  assert.equal(download({platform:'wopan',personal:true,selected:{...file,contentRevision:undefined}}).create(),undefined)
  assert.equal(download({path:[folder,folder]}).create(),undefined)
  assert.equal(download({platform:'uc'}).create(),undefined)
})

test('share renewal never changes guest or account mode and stops on cancellation or revoked access',async()=>{
  const guest=download({account:false})
  assert.deepEqual(await guest.create()(guest.valid),{...guest.source,bytes:42})
  assert.equal(guest.calls.includes('account'),false)
  for(const at of ['list:','list:abc','prepare','direct']) {
    for(const mode of ['cancel','generation','swap','mode','expired']){
      const s=download({account:mode!=='mode'})
      s.until=at
      s.during=()=>{
        if(mode==='cancel')s.current=false
        if(mode==='generation')s.generation+=2
        if(mode==='swap')s.local='other'
        if(mode==='mode')s.logged=true
        if(mode==='expired')s.expired=true
      }
      await assert.rejects(s.create()(s.valid),at+' '+mode)
      assert.equal(s.calls.at(-1),'cancel')
      assert.equal(s.calls.includes('direct'),at==='direct')
    }
  }
  const downgraded=download()
  downgraded.until='prepare'
  downgraded.during=()=>downgraded.logged=false
  await assert.rejects(downgraded.create()(downgraded.valid))
  assert.equal(downgraded.calls.includes('direct'),false)
})

test('guest renewal never consults a Quark browser login and stops on a local profile change',async()=>{
  const s=download({account:false})
  s.until='list:abc'
  s.during=()=>s.cookie='new-user'
  assert.deepEqual(await s.create()(s.valid),{...s.source,bytes:42})
  assert.equal(s.guestOnly,true)
  assert.equal(s.browserReads??0,0)
  const changed=download({account:false})
  changed.until='list:abc'
  changed.during=()=>changed.local='selected-account'
  await assert.rejects(changed.create()(changed.valid))
  assert.deepEqual(changed.calls,['list:','list:abc','cancel'])
  const late=download({platform:'baidu'})
  late.route.url='https://pan.baidu.com/s/1abc'
  late.path[0].grant='123456'
  late.rows.get('')[0].grant=late.path[0].grant
  late.logged=false
  late.until='prepare'
  late.during=()=>late.logged=true
  assert.equal((await late.create()(late.valid)).url,late.source.url)
})

test('public receipts are freshly issued, no stale URL or cookie ever goes to the new request',async()=>{
  const selected={...file,download:'https://yun.123pan.cn/previous'}
  const s=download({account:false,platform:'pan123',selected})
  s.route.url='https://www.123pan.cn/s/test'
  s.fresh.download=s.source.url='https://yun.123pan.cn/current'
  const ticket=await s.create()(s.valid)
  assert.deepEqual(ticket,{url:s.source.url,headers:{},bytes:42})
  assert.deepEqual(s.calls,['list:','list:abc','prepare','public','cancel'])
  const unsafe=download()
  unsafe.source.url=unsafe.fresh.download='https://cdn.quark.cn.other.invalid/wrong'
  await assert.rejects(unsafe.create()(unsafe.valid))
})

test('provider errors are sanitized and stale identity blocks each new invocation',async()=>{
  for (const personal of [true,false]) {
    const s=download({personal})
    s.until='direct'
    s.during=()=>{throw Error('https://cdn.invalid/source?secret=value&pwd=abcd Cookie:fixture')}
    const attempt=s.create()
    await assert.rejects(attempt(s.valid),error=>{
      assert.doesNotMatch(error.message,/https|secret|pwd|abcd|Cookie|fixture/)
      return true
    })
    assert.equal(s.calls.at(-1),personal?'close':'cancel')
    s.calls=[]
    s.owner='someone-else'
    await assert.rejects(attempt(s.valid))
    assert.deepEqual(s.calls,[])
  }
})

test('pausing a renewal in a paged listing closes the active transport before a late response',async()=>{
  for (const personal of [true,false]){
    const s=download({personal})
    const gate=Promise.withResolvers()
    s.wait=gate.promise
    const task=s.create()(s.valid)
    await new Promise(done=>setImmediate(done))
    s.current=false
    s.poll?.()
    const close=personal?'close':'cancel'
    assert.equal(s.calls.at(-1),close)
    gate.resolve()
    await assert.rejects(task)
    assert.equal(s.calls.filter(x=>x===close).length,1)
    assert.equal(s.calls.includes('direct'),false)
    assert.equal(s.poll,undefined)
  }
})

test('a synchronous cancellation hook closes an active share or drive even before the next guard tick',async()=>{
  for(const personal of [true,false]) {
    const s=download({personal})
    const gate=Promise.withResolvers()
    s.wait=gate.promise
    let stop
    const call=s.create()(s.valid,fn=>{stop=fn})
    assert.equal(typeof stop,'function')
    await new Promise(done=>setImmediate(done))
    const close=personal?'close':'cancel'
    stop()
    stop()
    assert.equal(s.calls.at(-1),close)
    gate.resolve()
    await assert.rejects(call)
    assert.equal(s.calls.filter(c=>c===close).length,1)
    assert.equal(s.calls.includes('direct'),false)
    assert.equal(s.poll,undefined)
  }
})

test('cancel before open or while DriveLogin.open is pending never leaks a late drive or starts a listing',async()=>{
  const early=download({personal:true})
  await assert.rejects(early.create()(early.valid,stop=>stop()))
  assert.deepEqual(early.calls,[])
  assert.equal(early.poll,undefined)
  const s=download({personal:true})
  const gate=Promise.withResolvers()
  s.opening=gate.promise
  let stop
  const call=s.create()(s.valid,fn=>{stop=fn})
  assert.deepEqual(s.calls,['open'])
  stop()
  gate.resolve()
  await assert.rejects(call)
  stop()
  assert.deepEqual(s.calls,['open','close'])
  assert.equal(s.poll,undefined)
})

test('matching name and size alone cannot authorize a moved, replaced, restricted or ambiguous original',async()=>{
  const md5='a'.repeat(32)
  for(const change of [{id:'another'},{name:'renamed'},{modified:91},{modified:undefined},{bytes:10},{md5:'b'.repeat(32)},
    {md5:undefined},{spaceId:'other'},{readOnly:true},{contentRevision:'other'},{exactBytes:false},{downloadBlocked:true}]){
    for(const personal of [true,false]) {
      const s=download({personal,selected:{...file,md5}})
      Object.assign(s.fresh,change)
      await assert.rejects(s.create()(s.valid))
      assert.equal(s.calls.includes('direct'),false)
    }
  }
  for (const personal of [true,false]) {
    const s=download({personal})
    s.rows.get(s.parent).push({...s.fresh})
    await assert.rejects(s.create()(s.valid))
    const stale=download({personal})
    stale.rows.get(personal?'0':'')[0].downloadBlocked=true
    await assert.rejects(stale.create()(stale.valid))
    assert.equal(stale.calls.includes('list:abc'),false)
  }
  const blocked=download()
  blocked.prepared=[{...blocked.fresh,downloadBlocked:true}]
  await assert.rejects(blocked.create()(blocked.valid))
  assert.equal(blocked.calls.includes('direct'),false)
})

test('Baidu personal and shared paths are tied to the original exact fs_ids',async()=>{
  const parent={...folder,id:'/folder',grant:'90071992547409939'}
  const selected={...file,id:'/folder/file',grant:'90071992547409941'}
  for(const personal of [true,false]){
    const args={platform:'baidu',personal,path:[parent],selected:personal ? selected : file}
    const ok=download(args)
    ok.route.url='https://pan.baidu.com/s/1abc'
    assert.deepEqual(await ok.create()(ok.valid),{...ok.source,bytes:42})
    const changed=download(args)
    changed.route.url=ok.route.url
    changed.rows.get(personal?'0':'')[0].grant='90071992547409940'
    await assert.rejects(changed.create()(changed.valid))
    assert.equal(changed.calls.includes('direct'),false)
    if(personal){
      ok.fresh.grant='90071992547409942'
      await assert.rejects(ok.create()(ok.valid))
      ok.selected.grant=undefined
      assert.equal(ok.create(),undefined)
    }
  }
})

test('CTFile link renewal re-opens only the selected workspace, including at the root', async()=>{
  const task=download({platform:'ctfile',personal:true,selected:{...file,spaceId:'987'},path:[]})
  const renew=task.create()
  assert.ok(await renew(task.valid))
  assert.equal(task.space,'987')
  task.reopened='123'
  await assert.rejects(renew(task.valid),/无法确认原文件或登录状态/)
  assert.equal(task.calls.filter(step=>step==='direct').length,1)
  for (const spaceId of [undefined,'0','bad']) {
    assert.equal(download({platform:'ctfile',personal:true,selected:{...file,spaceId},path:[]}).create(),undefined)
  }
})

test('a rounded entry is renewable only with two matching byte probes on the same listing',async()=>{
  for (const platform of ['ilanzou','feijipan','ctfile','lanzou']) {
    const spaceId=platform==='ctfile'?'9001':undefined
    const task=download({platform,personal:true,selected:{...file,exactBytes:false,bytes:4096,spaceId},
      path:[{...folder,spaceId}]})
    assert.equal(task.create(),undefined)
    const measured={bytes:4011,wifi:true}
    const renew=task.create(undefined,undefined,measured)
    assert.equal(typeof renew,'function')
    task.length=4011
    assert.equal((await renew(task.valid)).bytes,4011)
    for(const size of [undefined,4012]) {
      task.length=size
      await assert.rejects(renew(task.valid),/原文件/)
    }
    task.length=4011
    task.fresh.modified++
    await assert.rejects(renew(task.valid),/原文件/)
    assert.equal(task.calls.filter(step=>step==='length').length,3)
  }
})
