// Status, clock and identity events only. The native boundaries do not use
// a network, account credentials, file data or a local storage grant.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source=['drives/ReadRetry.ets','drives/Transport.ets','Personal.ets','CookieDrive.ets'].map(name=>readFileSync(
  new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('rcp','AccountStore','accountCookie','Date','setTimeout','clearTimeout',
  'publicAllowed','netdiskAgent','record',stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn {Personal,CookieDrive,DriveTransport}')

const status=(code,headers={},raw='')=>({statusCode:code,headers,toString:()=>raw})
const accepted=status(200,{},'{"status":200,"data":{"list":[]},"state":true,"errno":0}')
const failed=code=>Object.assign(new Error('transport'),{code})

function rig(platform,...events){
  const state={requests:[],delays:[],closed:0,cancelled:0,generation:0,identity:1,held:false,now:1_800_000_000_000}
  const timers=new Set()
  const schedule=(callback,delay)=>{
    const id=state.delays.push(delay)
    const next=()=>{if(timers.delete(id)){state.now+=delay;callback()}}
    timers.add(id)
    state.release=next
    if(!state.held)queueMicrotask(next)
    return id
  }
  const rcp={Request:class {constructor(url,method){this.route=new URL(url).pathname;this.method=method}},
    createSession:()=>({async fetch(req){
      state.requests.push(req)
      const reply=events.shift()
      if(reply instanceof Error)throw reply
      return reply??accepted
    },close(){state.closed++},cancel(){state.cancelled++}})}
  const watch=()=>{const key=state.generation;return ()=>state.generation===key}
  const {Personal,CookieDrive,DriveTransport}=load(rcp,{watching:watch,valid:watch(),confirm:async()=>state.identity===1},
    async()=>String(state.identity),class extends Date {static now(){return state.now}},schedule,
    timer=>timers.delete(timer),()=>true,'',row=>row)
  const drive=['quark','uc'].includes(platform)?new Personal(platform):['baidu','pan115'].includes(platform)?
    new CookieDrive(platform):new DriveTransport({platform,access:String(state.identity),cookie:false})
  drive.mediaParams=()=>({})
  const reader=['baidu','pan115'].includes(platform)?new Personal(platform):drive
  if(reader!==drive)reader.other=drive
  const budget={attempts:0,waited:0,current:watch()}
  return {state,drive,timers,budget,reader}
}

test('read-only retries stay on one route and share a 2 s / 5 s budget',async()=>{
  for(const platform of ['quark','uc']){
    const {state,drive}=rig(platform,status(503),failed(1007900028))
    assert.deepEqual(await drive.list('0'),[])
    assert.deepEqual(state.delays,[2000,5000])
    assert.equal(state.requests.length,3)
    assert.ok(state.requests.every(req=>req.method==='GET'&&req.route===state.requests[0].route))
    assert.equal(state.closed,1)
  }
  const {state,drive,budget}=rig('quark',status(502),accepted,status(408),accepted,status(504))
  const read=()=>drive.send('file/download','',{fids:['1']},budget)
  await read()
  await read()
  await assert.rejects(read())
  assert.deepEqual(state.delays,[2000,5000])
  assert.equal(state.requests.length,5)
  assert.ok(state.requests.every(req=>req.method==='POST'&&req.route.endsWith('/file/download')))
})

test('Baidu and 115 retry only explicitly opted-in metadata and location reads',async()=>{
  for(const [platform,route,query] of [['baidu','list',{}],['baidu','filemetas',{dlink:'1',fsids:'["1"]'}],
    ['baidu','locatedownload',{method:'locatedownload'}],['pan115','files',{}]]){
    const {state,drive,budget}=rig(platform,failed(1007900007),status(425))
    await drive.send(route,query,undefined,budget)
    assert.deepEqual(state.delays,[2000,5000])
    assert.equal(state.requests.length,3)
    assert.ok(state.requests.every(req=>req.method==='GET'&&req.route===state.requests[0].route))
  }
})

test('user-entered directory reads opt in while first-page login probes and post-write receipt checks do not',async()=>{
  for(const platform of ['baidu','pan115','quark','uc']){
    const reply=status(200,{},'{"errno":0,"list":[],"state":true,"data":[]}')
    const first=rig(platform,status(503),['baidu','pan115'].includes(platform)?reply:accepted)
    assert.deepEqual(await first.reader.list('0'),[])
    assert.deepEqual(first.state.delays,[2000])
    const login=rig(platform,status(503))
    await assert.rejects(login.reader.list('0',true))
    assert.deepEqual(login.state.delays,[])
    const internal=rig(platform,status(503))
    await assert.rejects(['baidu','pan115'].includes(platform)?
      internal.drive.list('0'):internal.drive.send('task',''))
    assert.deepEqual(internal.state.delays,[])
  }
})

test('the ordinary download caller can stop an active read before any new request',async()=>{
  const {drive,state}=rig('quark',status(502))
  state.held=true
  let active=true
  const pending=assert.rejects(drive.download({id:'1'},false,()=>active),/取消|停止/)
  await new Promise(resolve=>setImmediate(resolve))
  assert.deepEqual(state.delays,[2000])
  active=false
  state.release()
  await pending
  assert.equal(state.requests.length,1)
})

test('a short Retry-After is a lower bound, malformed, duplicated or excessive waits stop the read',async()=>{
  for(const [header,wait] of [['4',4000],[['1'],2000],[new Date(1_800_000_006_000).toUTCString(),6000],
    [['1','2'],0],['NaN',0],['9999999999999999999999999999',0],['11',0],['-1',0]]){
    const {state,drive}=rig('quark',status(503,{'ReTrY-AfTeR':header}))
    if(wait)await drive.list('0')
    else await assert.rejects(drive.list('0'))
    assert.deepEqual(state.delays,wait?[wait]:[])
    assert.equal(state.requests.length,wait?2:1)
  }
  const {state,drive}=rig('quark',status(503,{'retry-after':'6'}),status(502))
  await assert.rejects(drive.list('0'))
  assert.deepEqual(state.delays,[6000])
})

test('permission refusals, throttling, unknown errors and non-read operations never enter backoff',async()=>{
  for(const answer of [status(401),status(403),status(429,{'Retry-After':'2'}),status(503,{},'{"code":401}'),
    status(500,{},'{"error":"captcha_required"}'),status(200,{},'{"status":429}'),status(302),
    failed(1007900042),failed(1007900060),failed(1007900009),failed(1),new Error('timeout')]){
    const {state,drive}=rig('quark',answer)
    await assert.rejects(drive.list('0'))
    assert.equal(state.requests.length,1)
    assert.deepEqual(state.delays,[])
  }
  for(const [platform,route] of [['quark','file'],['quark','file/delete'],['uc','share/sharepage/save'],
    ['quark','task'],['quark','file/v2/play'],['baidu','filemanager'],['pan115','files/move']]){
    const {state,drive,budget}=rig(platform,status(503))
    await assert.rejects(drive.send(route,platform==='quark'||platform==='uc'?'':{},route==='task'?undefined:{},budget))
    assert.equal(state.requests.length,1)
    assert.deepEqual(state.delays,[])
  }
})

test('closing, changing the login generation or invalidating the caller during backoff aborts before reissuing',async()=>{
  for(const platform of ['quark','pan115']){
    for(const cause of ['close','generation','identity','caller']){
      const {state,drive,budget,timers}=rig(platform,status(502))
      state.held=true
      const job=platform==='quark'?drive.send('file/download','',{fids:['1']},budget):
        drive.send('files',{},undefined,budget)
      const finished=assert.rejects(job)
      await new Promise(resolve=>setImmediate(resolve))
      assert.equal(timers.size,1)
      if(cause==='close')drive.close()
      else {
        if(cause==='generation')state.generation++
        if(cause==='identity')state.identity++
        if(cause==='caller')budget.current=()=>false
        state.release()
      }
      await finished
      assert.equal(timers.size,0)
      assert.equal(state.requests.length,1)
      assert.equal(state.closed,1)
    }
  }
})

test('Drive v1 limits recovery to the exact ordinary original GET and rechecks its session',async()=>{
  for(const platform of ['xunlei','pikpak']){
    const query=platform==='pikpak'?'thumbnail_size=SIZE_SMALL':
      '_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE&with=hdr10&with=subtitle_files&with=task&with=public_share_tag'
    const path='/drive/v1/files/1?'+query
    const original=()=>({method:'GET',path,headers:{Authorization:'Bearer 1'}})
    const {drive,state}=rig(platform,status(503),status(200,{},'{}'))
    await drive.send(original())
    assert.deepEqual(state.delays,[2000])
    assert.equal(state.requests.length,2)
    for(const change of [{path:path+'&more=1'},{path:'/drive/v1/tasks/1'},{path:'/drive/v1/files?'+query},
      {method:'POST'},{body:'{}'},{location:true},{uploadCreate:true},{headers:{Authorization:'Bearer 1','X-Captcha-Token':'1'}}]){
      const other=rig(platform,status(503))
      await assert.rejects(other.drive.send({...original(),...change}))
      assert.deepEqual(other.state.delays,[])
      assert.equal(other.state.requests.length,1)
    }
    const stale=rig(platform,status(503))
    stale.state.held=true
    const request=assert.rejects(stale.drive.send(original()))
    await new Promise(resolve=>setImmediate(resolve))
    stale.state.generation++
    stale.state.release()
    await request
    assert.equal(stale.state.requests.length,1)
  }
})
