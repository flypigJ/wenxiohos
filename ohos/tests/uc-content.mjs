// Local UC fixtures. Neither browser credentials nor a CDN are accessed.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const read=name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
const panel=read('CloudPanel.ets')
const ui=['confirmUc','downloadUc','canUcShare','action','finishScan','stopBatch','clearSelection','liveFile'].map(name=>{
  const start=panel.search(new RegExp('^  private (?:async )?'+name+'\\(', 'm'))
  assert.ok(start>=0,name)
  return panel.slice(start,panel.indexOf('\n  }',start)+4)
}).join('\n')
const source=['../core/Links.ts','Files.ts','ContentLinks.ts','UcContent.ets','Personal.ets','UcPlayable.ets']
  .map(read).join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load=new Function('AccountStore','accountCookie','rcp','DriveLogin','Queue','FolderJob','touchFeedback','displaySize','ShareDownload','Options',
  stripTypeScriptTypes(source+'\nclass Panel {\n'+ui+'\n}',{mode:'transform'})+'\nreturn {Personal,UcPlayable,Panel}')

const cookie='__pus=fixture; __puus=session; __pugs=other; __puuid=device'
const cdn='https://file.uc.cn/video?id=fixture'
const file={id:'movie',name:'测试 #2.MKV',folder:false,bytes:16384,modified:1723399999000,download:''}
const folder={id:'folder',name:'演示',folder:true,bytes:0,download:''}
const original={fid:file.id,size:file.bytes,download_url:cdn}
const page={list:[{fid:file.id,file_name:file.name,size:file.bytes,updated_at:file.modified}]}
const sample=(total=16384)=>({status:206,headers:{'Content-Range':'bytes 0-0/'+total,
  'Content-Length':'1','Content-Type':'video/mp4'},body:[0]})
const track=(resolution='high',width=1280,height=720,size=4096,url=cdn)=>({
  accessable:true,resolution,trans_status:'success',supports_format:'mp4',
  video_info:{width,height,size,url,hls_type:'none'}
})
const tracks=(...video_list)=>({fid:file.id,size:file.bytes,video_list})
const tick=()=>new Promise(resolve=>setImmediate(resolve))

function fixture(replies) {
  const state={version:1,owner:'A',cookie,calls:[],cancelled:0,closed:0}
  const store={watching:()=>{const v=state.version;return ()=>state.version===v},expired:()=>false,
    ownerId:()=>state.owner,downloadId:()=>state.owner,downloadOwner:async()=>state.owner}
  const rcp={
    Request:class { constructor(url,method,headers,body) {
      Object.assign(this,{url:new URL(url),method,headers,body:body&&JSON.parse(body)})
    }},
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      return {
        cancel(){state.cancelled++},close(){state.closed++},
        async fetch(req) {
          state.calls.push(req)
          assert.equal(req.url.protocol,'https:')
          const next=replies.shift()
          const reply=typeof next==='function'?await next(state):next
          assert.ok(reply,'unexpected request')
          if(req.url.host==='pc-api.uc.cn') {
            return {statusCode:reply.http??200,toString:()=>JSON.stringify(reply.response??{status:200,code:0,data:reply})}
          }
          for (const byte of reply.body??[]) req.destination?.(Uint8Array.of(byte).buffer)
          return {statusCode:reply.status,headers:reply.headers}
        }
      }
    }
  }
  const login={open:async()=>state.open?state.open():state.drive.forkReader(),expired:e=>/登录已过期/.test(e.message)}
  state.tasks=[]
  state.dialogs=[]
  state.messages=[]
  state.failures=[]
  state.options={temporaryShares:true,ucGuest:true}
  const queue={options:()=>state.options,async add(url,name,headers,batch,bytes,platform,owner,valid,refresh,fast,temporary) {
    if(state.enqueue) await state.enqueue()
    if(valid()) state.tasks.push({url,name,headers,batch,bytes,platform,owner,refresh,fast,temporary})
  }}
  const api=load(store,async()=>state.cookie,rcp,login,queue,class{cancel(){}},()=>{},n=>n+' B',
    class{constructor(...args){return state.route(...args)}},class{temporaryShares=true;ucGuest=true})
  const drive=new api.Personal('uc',undefined,cookie)
  state.panel=Object.assign(new api.Panel(),{
    account:drive,stack:[],folderStamp:0,listingCurrent:store.watching(),link:{platform:'uc'},drive:true,
    readOnly:()=>false,toast:v=>state.messages.push(v),failure:e=>state.failures.push(e.message),
    getUIContext:()=>({showAlertDialog:d=>state.dialogs.push(d)}),downloadBatch:()=>{state.original=true}
  })
  return Object.assign(state,api,{drive,store,login})
}

test('only UC member, sort and original-file API use the desktop profile; media authorization stays on UC',async()=>{
  const s=fixture([{nickname:'fixture'},page,[original],sample()])
  await s.drive.connect()
  const [row]=await s.drive.list('0')
  const ticket=await s.drive.direct(row)
  assert.equal(s.calls.length,4)
  const [member,sort,fileApi,probe]=s.calls
  for(const call of [member,sort,fileApi]) assert.match(call.headers['User-Agent'],/uc-cloud-drive\/1\.6\.1/)
  assert.equal(fileApi.url.searchParams.get('ve'),'1.6.1')
  assert.deepEqual(fileApi.body,{fids:['movie']})
  assert.equal(probe.method,'GET')
  assert.equal(probe.headers.Range,'bytes=0-0')
  assert.equal(probe.headers['Accept-Encoding'],'identity')
  assert.equal(probe.headers.Cookie,'__pus=fixture; __puus=session; __pugs=other')
  assert.match(probe.headers['User-Agent'],/Chrome\/120\./)
  assert.equal(ticket.headers.Range,undefined)
  assert.equal(ticket.bytes,file.bytes)
})

test('UC originals reject substitute media, malformed totals, denials and account changes before release',async()=>{
  for(const reply of [sample(512),{...sample(),status:302},{...sample(),status:403},
    {...sample(),body:[]},{...sample(),body:[0,1]},
    ...[{'content-range':'bytes 0-0/16384'},{'Content-Range':'bytes 1-1/16384'},
      {'Content-Type':'text/html'},{'Content-Length':'1e0'},{'Content-Encoding':'gzip'}]
      .map(h=>({...sample(),headers:{...sample().headers,...h}})),
    state=>{state.version++;return sample()},state=>{state.cookie='changed';return sample()}]) {
    const s=fixture([[original],reply])
    await assert.rejects(s.drive.direct(file))
    assert.equal(s.calls.length,2)
  }
  for(const fields of [{can_download:false},{url:cdn,download_url:'https://file.uc.cn.attacker.invalid/'},
    {download_url:'https://file.uc.cn/file?__puus=example'},{download_url:'https://file.uc.cn:444/video'}]) {
    const s=fixture([[{...original,...fields}],sample()])
    await assert.rejects(s.drive.direct(file))
    assert.equal(s.calls.length,1)
  }
  const s=fixture([[{...original,size:undefined}],sample()])
  assert.equal((await s.drive.direct({...file,bytes:0,exactBytes:false})).bytes,file.bytes)
})

test('the highest accessible complete MP4 has its own size; metadata inspection never fetches a media URL',async()=>{
  const tracksData=tracks(track('low',640,360),{...track('4k'),accessable:false},
    {...track('2k'),supports_format:'m3u8'},track(),{...track('super'),trans_status:'running'})
  const s=fixture([tracksData,tracksData,sample(4096)])
  const quality=await s.drive.ucQuality(file)
  assert.deepEqual(quality,{resolution:'high',width:1280,height:720,size:4096})
  assert.equal(s.calls.length,1)
  const api=s.calls[0]
  assert.equal(api.url.pathname,'/1/clouddrive/file/v2/play')
  assert.deepEqual(api.body,{fid:'movie',resolutions:'low,normal,high,super,2k,4k',supports:'fmp4_av,m3u8'})
  assert.match(api.headers['User-Agent'],/Chrome\/120\./)
  const result=await s.drive.ucVersion(file,quality)
  assert.equal(result.url,cdn)
  assert.equal(result.bytes,4096)
  assert.equal(result.headers.Range,undefined)
  assert.equal(s.calls.length,3)
})

test('UC transcodes reject denied or stale profiles, ambiguous streams and any scheme or destination outside HTTPS UC',async()=>{
  const q=track()
  for(const invalid of [{...tracks(q),fid:'other'},{...tracks(q),size:1},{...tracks(q),size:'16384.0'},
    {...tracks(q),disableDownload:true},tracks({...q,accessable:'false'}),tracks({...q,accessable:undefined}),
    tracks({...q,supports_format:'fmp4'}),tracks({...q,trans_status:'failed'}),tracks({...q,resolution:'8k'}),
    tracks(q,{...q,video_info:{...q.video_info,url:cdn+'&different=1'}}),
    ...[{hls_type:'encrypted'},{format:'m3u8'},{fid:'other'},{size:0},{width:'1280.0'},{height:65535},
      {url:'https://evil.invalid/video'},{url:'https://file.uc.cn/live.m3u8'},
      {url:'https://file.uc.cn/media?cookie=secret'},{url:'https://user@file.uc.cn/movie'},
      {url:'http://file.uc.cn/movie'}].map(fields=>tracks({...q,video_info:{...q.video_info,...fields}})),
    {response:{status:200,code:0,success:false,data:tracks(q)}}]) {
    const s=fixture([invalid])
    await assert.rejects(s.drive.ucQuality(file))
    assert.equal(s.calls.length,1)
  }
  for(const patch of [{folder:true},{downloadBlocked:true},{name:'audio.mp3'},{id:''},{id:undefined},
    {bytes:0,exactBytes:true},{space:true}]) {
    const s=fixture([])
    await assert.rejects(s.drive.ucQuality({...file,...patch}))
    assert.equal(s.calls.length,0)
  }
})

test('the optional fid is accepted only for a known original size with a matching echo',async()=>{
  const data={...tracks(track()),fid:undefined}
  assert.equal((await fixture([data]).drive.ucQuality(file)).resolution,'high')
  await assert.rejects(fixture([data]).drive.ucQuality({...file,bytes:0,exactBytes:false}))
  await assert.rejects(fixture([{...data,size:undefined}]).drive.ucQuality(file))
  await assert.rejects(fixture([{...data,size:123}]).drive.ucQuality(file))
})

test('an MP4 only enters the UC queue after confirmation; a new better profile cannot silently replace it',async()=>{
  const version=track()
  const s=fixture([tracks(version),page,tracks(track('4k',3840,2160,8192),version),sample(4096)])
  const pageView=s.panel
  pageView.action('下载',[file])
  assert.ok(s.original)
  assert.equal(s.calls.length,0)
  pageView.action('下载可播放版本',[file])
  await tick()
  assert.equal(s.calls.length,1)
  assert.equal(s.tasks.length,0)
  assert.equal(s.dialogs.length,1)
  const dialog=s.dialogs[0]
  assert.equal(dialog.title,'下载可播放版本')
  assert.match(dialog.message,/高清 1280×720/)
  assert.match(dialog.message,/4096 B/)
  assert.match(dialog.message,/转码/)
  assert.doesNotMatch(dialog.message,/fixture|https:|__pus/)
  dialog.secondaryButton.action()
  dialog.secondaryButton.action()
  await tick()
  assert.deepEqual(s.failures,[])
  assert.equal(s.tasks.length,1)
  const task=s.tasks[0]
  assert.equal(task.url,cdn)
  assert.equal(task.name,'测试 _2（高清 1280×720）.mp4')
  assert.equal(task.bytes,4096)
  assert.equal(task.owner,'A')
  assert.equal(task.platform,'uc')
  assert.equal(task.headers.Range,undefined)
  assert.equal(typeof task.refresh,'function')
  assert.equal(s.calls.some(r=>r.url.pathname.endsWith('/file/download')),false)
  assert.equal(pageView.scanning,false)
})

test('cancel, dismissal, a stale folder and an account switch at confirmation keep both the original and the queue untouched',async()=>{
  for(const stop of ['cancel','dismiss','switch','folder']) {
    const s=fixture([tracks(track())])
    s.panel.action('下载可播放版本',[file])
    await tick()
    const dialog=s.dialogs[0]
    if(stop==='cancel') dialog.primaryButton.action()
    if(stop==='dismiss') s.panel.disposed=true
    if(stop==='switch') s.version++
    if(stop==='folder') s.panel.folderStamp++
    dialog.secondaryButton.action()
    await tick()
    assert.equal(s.calls.length,1)
    assert.equal(s.tasks.length,0)
    assert.ok(!s.original)
  }
})

test('a changed source, transcode, or actual MP4 length cannot substitute for the confirmed version',async()=>{
  for(const replies of [
    [{list:[{...page.list[0],file_name:'other.mkv'}]}],
    [{list:[{...page.list[0],size:1000}]}],
    [{list:[{...page.list[0],can_download:false}]}],
    [page,tracks(track('high',1280,720,2048))],
    [page,tracks(track('high',1000))],
    [page,tracks(track('low'))],
    [page,tracks(track()),sample(1000)],
    [page,tracks(track()),{...sample(4096),headers:{...sample(4096).headers,'Content-Type':'video/mp2t'}}],
    [page,tracks(track()),{...sample(4096),status:302}],
    [page,tracks(track()),state=>{state.version++;return sample(4096)}]
  ]) {
    const s=fixture([tracks(track()),...replies])
    s.panel.action('下载可播放版本',[file])
    await tick()
    s.dialogs[0].secondaryButton.action()
    await tick()
    assert.equal(s.tasks.length,0)
    assert.equal(s.panel.scanning,false)
    assert.equal(s.calls.length,1+replies.length)
  }
})

test('a rendition renews only for its original account, directory path and exact quality',async()=>{
  const root={list:[{fid:'folder',file_name:'演示',dir:true}]}
  const rendition={resolution:'high',width:1280,height:720,size:4096}
  const fresh='https://file.uc.cn/updated.mp4'
  const s=fixture([root,page,tracks(track('4k'),track('high',1280,720,4096,fresh)),sample(4096)])
  const chose={...rendition}
  const video=new s.UcPlayable(file,[folder])
  const refresh=video.refresh('A',chose)
  chose.size=777
  const source=await refresh(()=>true)
  assert.equal(source.bytes,4096)
  assert.equal(source.url,fresh)
  assert.deepEqual(s.calls.slice(0,2).map(req=>req.url.searchParams.get('pdir_fid')),['0','folder'])
  s.version++
  await assert.rejects(refresh(()=>true))
  assert.equal(s.calls.length,4)
  for(const bad of [{list:[]},{list:[{...root.list[0],file_name:'another'}]}]) {
    const invalid=fixture([bad])
    await assert.rejects(new invalid.UcPlayable(file,[folder]).refresh('A',rendition)(()=>true))
    assert.equal(invalid.calls.length,1)
  }
})

test('stop cancels an in-flight version request and a delayed account open cannot leak a reader',async()=>{
  const gate=Promise.withResolvers()
  const s=fixture([()=>gate.promise])
  s.panel.action('下载可播放版本',[file])
  await tick()
  s.panel.stopBatch()
  gate.resolve(tracks(track()))
  await tick()
  assert.equal(s.cancelled,1)
  assert.equal(s.dialogs.length,0)
  assert.equal(s.tasks.length,0)
  const opening=Promise.withResolvers()
  s.open=()=>opening.promise
  const video=new s.UcPlayable(file,[])
  const refresh=video.refresh('A',{resolution:'high',width:1280,height:720,size:4096})
  let cancel,closed=0
  const pending=refresh(()=>true,fn=>{cancel=fn})
  cancel()
  opening.resolve({close:()=>closed++})
  await assert.rejects(pending)
  assert.equal(closed,1)
})

test('a late metadata result from a dismissed read never reopens the quality dialog',async()=>{
  const s=fixture([])
  const gate=Promise.withResolvers()
  const pending=s.panel.downloadUc({quality:()=>gate.promise})
  s.panel.stopBatch()
  gate.resolve({resolution:'high',width:1280,height:720,size:4096})
  await pending
  assert.equal(s.dialogs.length,0)
  assert.equal(s.panel.scanning,false)
})

// Only exercise ownership of a temporary receipt here. ShareDownload and
// TemporaryCopies exercise their own providers in the dedicated suites.
function sharedUc(replies=[tracks(track()),page,tracks(track()),sample(4096)]){
  const s=fixture(replies)
  const selected={...file,id:'selected'}
  const child={cancel(){}}
  s.restores=0
  s.releases=0
  s.logins=0
  s.lease={id:'receipt',confirmed:true,item:{file,path:[folder]},release:()=>s.releases++}
  s.ticket={lease:s.lease,owner:s.owner,source:{bytes:file.bytes,url:'original'}}
  s.route=(link,options,session,valid)=>{
    assert.equal(link.platform,'uc')
    assert.notEqual(options,s.options)
    assert.equal(options.ucGuest,false)
    assert.equal(options.temporaryShares,true)
    assert.equal(session,child)
    return {
      async select(items,path){
        assert.deepEqual(items,[selected])
        assert.deepEqual(path,[])
        return items
      },
      async ticket(item,path,playback=false){
        assert.equal(valid(),true)
        assert.equal(item.id,selected.id)
        assert.equal(playback,false)
        s.restores++
        await s.preparing?.promise
        return s.ticket
      },
      hasSubmitted(){return !!s.restores},close(){}
    }
  }
  Object.assign(s.panel,{account:undefined,drive:false,items:[selected],session:{fork:()=>child},requestLogin:()=>s.logins++})
  s.start=()=>s.panel.action('下载可播放版本',[selected])
  s.approve=async()=>{
    const dialog=s.dialogs.at(-1)
    dialog.secondaryButton.action()
    dialog.secondaryButton.action()
    await tick()
  }
  return s
}

test('UC shared rendition requires two choices, holds one verified copy and queues the MP4 with its receipt',async()=>{
  const s=sharedUc()
  s.start()
  s.start()
  assert.equal(s.dialogs.length,1)
  assert.match(s.dialogs[0].message,/临时转存/)
  assert.equal(s.restores,0)
  await s.approve()
  assert.equal(s.restores,1)
  assert.equal(s.releases,0)
  assert.equal(s.tasks.length,0)
  assert.match(s.dialogs[1].message,/高清 1280×720/)
  const gate=Promise.withResolvers()
  s.enqueue=()=>gate.promise
  await s.approve()
  assert.equal(s.releases,0)
  gate.resolve()
  await tick()
  assert.deepEqual(s.failures,[])
  assert.equal(s.releases,1)
  assert.equal(s.tasks.length,1)
  assert.equal(s.tasks[0].temporary,s.lease.id)
  assert.equal(s.tasks[0].url,cdn)
  assert.equal(s.tasks[0].bytes,4096)
  assert.equal(s.tasks[0].owner,s.owner)
  assert.equal(typeof s.tasks[0].refresh,'function')
  assert.equal(s.options.ucGuest,true)
  assert.equal(s.restores,1)
})

test('UC share cannot create a copy on missing login, disabled consent, blocked items or stale first approval',async()=>{
  for(const stop of ['login','setting','file','path','cancel','changed','switch','disabled']){
    const s=sharedUc()
    if(stop==='login')s.owner=''
    if(stop==='setting')s.options.temporaryShares=false
    if(stop==='file')s.panel.items[0].restoreBlocked=true
    if(stop==='path')s.panel.stack=[{...folder,downloadBlocked:true}]
    s.start()
    if(stop==='login')assert.equal(s.logins,1)
    if(['cancel','changed','switch','disabled'].includes(stop)){
      if(stop==='cancel')s.dialogs[0].primaryButton.action()
      if(stop==='changed')s.panel.items=[{...s.panel.items[0],name:'changed'}]
      if(stop==='switch')s.version++
      if(stop==='disabled')s.options.temporaryShares=false
      await s.approve()
    }else assert.equal(s.dialogs.length,0)
    assert.equal(s.restores,0,stop)
    assert.equal(s.calls.length,0,stop)
  }
})

test('UC share rejects uncertain originals or playback denials without queuing an original or retrying a copy',async()=>{
  for(const stop of ['guest','receipt','account','length','identity','digest','denied','pending']){
    const s=sharedUc(stop==='denied'?[tracks({...track(),accessable:false})]:undefined)
    if(stop==='guest')s.ticket.lease=undefined
    if(stop==='receipt')s.lease.confirmed=false
    if(stop==='account')s.ticket.owner=''
    if(stop==='length')s.ticket.source.bytes=1
    if(stop==='identity')s.lease.item.file=s.panel.items[0]
    if(stop==='digest'){
      s.panel.items[0].contentRevision='a'.repeat(32)
      s.lease.item.file={...file,md5:'b'.repeat(32)}
    }
    if(stop==='pending')s.preparing=Promise.withResolvers()
    s.start()
    await s.approve()
    if(stop==='pending'){s.panel.stopBatch();s.preparing.resolve();await tick()}
    assert.equal(s.dialogs.length,1,stop)
    assert.equal(s.restores,1,stop)
    assert.equal(s.releases,stop==='guest'?0:1,stop)
    assert.equal(s.tasks.length,0,stop)
  }
})

test('UC sharing keeps the same receipt on renewal after creating the child updates the parent date',async()=>{
  const root={list:[{fid:folder.id,file_name:folder.name,dir:true,updated_at:file.modified}]}
  const s=sharedUc([tracks(track()),page,tracks(track()),sample(4096),root,page,tracks(track()),sample(4096)])
  s.start()
  await s.approve()
  await s.approve()
  const ticket=await s.tasks[0].refresh(()=>true)
  assert.equal(ticket.bytes,4096)
  assert.equal(s.restores,1)
  assert.equal(s.releases,1)
})

test('UC share releases its copy exactly once on dismiss, stale confirmation or failed queue handoff',async()=>{
  for(const stop of ['cancel','back','close','switch','folder','queue','during']){
    const s=sharedUc()
    s.start()
    await s.approve()
    const dialog=s.dialogs[1]
    if(stop==='cancel')dialog.primaryButton.action()
    if(stop==='back'){
      let dismissed=false
      dialog.onWillDismiss({dismiss(){dismissed=true}})
      assert.ok(dismissed)
    }
    if(stop==='close')s.panel.stopBatch()
    if(stop==='switch')s.version++
    if(stop==='folder')s.panel.folderStamp++
    if(stop==='queue')s.enqueue=()=>{throw Error('queue')}
    if(stop==='during')s.enqueue=()=>{s.panel.stopBatch();assert.equal(s.releases,0)}
    await s.approve()
    assert.equal(s.restores,1,stop)
    assert.equal(s.releases,1,stop)
    assert.equal(s.tasks.length,0,stop)
    assert.equal(s.panel.scanning,false,stop)
  }
})
