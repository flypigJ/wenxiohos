// Device APIs and the network are synthetic. Execute the real tap, share
// relisting, provider operations, owner binding, queue commit and cleanup.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { createHash, randomUUID } from 'node:crypto'
import {extension, mimeOf} from '../entry/src/main/ets/media/MediaFormat.ts'
import { stripTypeScriptTypes } from 'node:module'

const source = name => readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const modules = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/ContentLinks.ts',
  'cloud/drives/Protocol.ts','cloud/Capabilities.ts','cloud/Restore.ts','cloud/QuarkFast.ets','cloud/Personal.ets',
  'cloud/ShareSession.ets','cloud/Original.ets','cloud/TemporaryDownload.ts','cloud/TemporaryBook.ts',
  'cloud/TemporaryCopies.ets','cloud/ShareDownload.ets','transfers/TransferModel.ts','transfers/Folder.ts',
  'transfers/DownloadSource.ets','transfers/Queue.ets'].map(source).join('\n')
const page = source('cloud/CloudPanel.ets')
const panel = ['finishScan','stopBatch','downloadBatch','preview'].map(key => {
  const start=page.search(new RegExp('^  private (?:async )?'+key+'\\(','m'))
  assert.ok(start>=0)
  return page.slice(start,page.indexOf('\n  }',start)+4)
}).join('\n')
const factory = new Function('AccountStore','DriveLogin','accountCookie','rcp','fs','hash','util','request',
  'setTimeout','clearTimeout','touchFeedback','canList','WifiAccess','DriveRanges',
  stripTypeScriptTypes(modules+'\nclass Panel {\n'+panel+'\n}',{mode:'transform'})+
  '\nreturn {Queue,Options,Phase,TemporaryCopies,ShareSession,ShareDownload,shareRoute,Personal,Panel}')
const cookie = '__pus=onlyme; __puus=synthetic'
const ctx={filesDir:'/app'}
const dir = '/app/transfers/'
const token='secret-share-ticket'
const size=330543057
const selected={id:'remote',name:'sample.hap',bytes:size,folder:false,download:''}
async function environment(item=selected){
  const s = { events:[], removed:[], toasts:[], login:false, serial:0, user:'user-x', active:'local-x',
    dirs:new Map([['0',[]]]), files:new Map([['/app/transfers','']]), timers:new Set(), messages:[] }
  const store = {
    watching(){const before=s.active;return ()=>before===s.active},onRevoked(){},
    ownerId:()=>s.active,downloadId:()=>s.active,downloadOwner:async()=>s.active,knownWeb:()=>false,
    ownerAvailable:()=>true,expired:()=>false,active:()=>({subject:s.user})
  }
  const login = { expired:e=>e.message.includes('登录已过期'), open:async()=>new api.Personal('quark',undefined,cookie) }
  const fs={OpenMode:{},accessSync:p=>s.files.has(p),readTextSync:p=>s.files.get(p),openSync:p=>({fd:p}),
    statSync:p=>({size:s.files.get(p)?.length}),fsyncSync(){},closeSync(){},unlinkSync:p=>s.files.delete(p),
    writeSync(p,b){s.files.set(p,Buffer.from(b).toString());return b.byteLength},
    renameSync(a,b){
      if (s.receiptFull && b.endsWith('temporary-copies.json')) throw new Error('storage')
      if (s.diskFull && b.endsWith('queue.json')) throw new Error('storage')
      s.files.set(b,s.files.get(a));s.files.delete(a)
    }}
  const hash={createHash(name){
    const h=createHash(name)
    return {update:data=>h.update(Buffer.from(data)),digest:()=>h.digest('hex')}
  }}
  const util={generateRandomUUID:()=>randomUUID(),TextEncoder:class{encodeInto(v){return new TextEncoder().encode(v)}}}
  const agent={Mode:{BACKGROUND:0},Action:{DOWNLOAD:0},Network:{ANY:0,WIFI:1},async remove(){s.events.push('remove-task')},
    async create(c,config){s.config=config;s.events.push('reserve');return {tid:'t1'}}}
  const rcp = { Request:class{constructor(url,m,h,b){this.url=new URL(url);this.headers=h;this.body=b?JSON.parse(b):{}}},
    createSession(){return {close(){},cancel(){},async fetch({url,body,headers}){
      const k=url.pathname.replace('/1/clouddrive/','')
      s.events.push(k)
    if(s.expireAt===k){s.expireAt='';return {statusCode:401,toString:()=>''}}
      let data
      const parent=url.searchParams.get('pdir_fid')||'0'
      switch(k) {
        case '/account/info':data={uid:s.user};break
        case 'share/sharepage/token':data={stoken:token};break
        case 'share/sharepage/detail':data={list:[{fid:'remote',size,file_name:item.name,share_fid_token:'grant',
          allow_download:!s.deny,allow_save:!s.noSave,dir:false}]};break
        case 'file/sort':data={list:s.dirs.get(parent),allow_download:s.block!=='directory'};break
        case 'file':{
          const fid='created'+(++s.serial)
          s.dirs.get(body.pdir_fid).push({fid,file_name:body.file_name,dir:true,pdir_fid:body.pdir_fid})
          s.dirs.set(fid,[])
          data={fid:s.wrongDirectory===s.serial?'wrong-directory':fid}
          break
        }
        case 'share/sharepage/save':{
          s.save=body
          s.before=JSON.parse(s.files.get(dir+'temporary-copies.json'))
          s.dirs.get(body.to_pdir_fid).push({fid:'private',file_name:item.name,dir:false,allow_download:s.block!=='file',size,pdir_fid:body.to_pdir_fid})
          s.onSave?.()
          data={task_id:'save'}
          break
        }
        case 'task':data={task_id:'save',status:2,save_as:{save_as_top_fids:['private']}};break
        case 'chat/conv/list':data={conversations:[{conversation_type:3,conversation_id:'mine'}]};break
        case 'chat/conv/msg/list':data={msgs:[]};break
        case 'chat/conv/msg/batch_send':
          s.messages.push(body);data={send_msg_list:[{conversation_id:'mine',store_msg_id:'msg1'}]};break
        case 'chat/conv/file/acquire_dl_token':data={token:'fast-token'};break
        case 'file/download':
          s.content=body
          data=[{fid:'private',allow_download:s.block!=='direct',size,download_url:'https://cdn.drive.quark.cn/content?ticket=private-ticket'}]
          break
        case 'file/delete':{
          for(const fid of body.filelist) {
            s.removed.push(fid)
            for(const rows of s.dirs.values()) {
              const ndx=rows.findIndex(row=>row.fid===fid)
              if(ndx>=0)rows.splice(ndx,1)
            }
          }
          data={success:true}
          break
        }
        default:throw new Error('unhandled '+k)
      }
      return {statusCode:200,toString:()=>JSON.stringify({code:0,status:200,success:true,data,
        allow_download:!(s.block==='outer'&&k==='file/sort'||s.block==='response'&&k==='file/download')})}
    }}}
  }
  const api=factory(store,login,async()=>cookie,rcp,fs,hash,util,{agent},
    fn=>{if (fn.length===1) queueMicrotask(fn);else s.timers.add(fn);return fn},fn=>s.timers.delete(fn),()=>s.events.push('vibrate'),
    ()=>false,{unmetered:()=>true},class{})
  const {Queue,Phase,TemporaryCopies,ShareSession,Panel}=api
  Queue.schedule=()=>{}
  Queue.start=async row=>{row.phase=Phase.Paused}
  await Queue.init(ctx)
  TemporaryCopies.init(ctx)
  const link={platform:'quark',url:'https://pan.quark.cn/s/example',name:'',label:'夸克网盘',code:'test-code'}
  const panel=Object.assign(new Panel(),{link,stack:[],session:new ShareSession(link),toast:v=>s.toasts.push(v),
    requestLogin(files,preview){s.login=true;s.replay=[files,preview]},failure:e=>{s.error=e.message},onMedia(...params){s.opened=params},mediaFolder:()=>undefined})
  return Object.assign(s,api,{store,link,panel,run:()=>panel.downloadBatch([selected]),
    async sweep(){await TemporaryCopies.sweep(TemporaryCopies.ledger)},
    stored:()=>s.files.get(dir+'temporary-copies.json')})
}

test('route defaults follow signed Quark/UC, guest UC and only Guangya 207 needs a copy',async()=>{
  const {shareRoute:r,Options}=await environment()
  const opts=new Options()
  for(const p of ['quark','uc','baidu','c139','pan123','pikpak','xunlei','aliyun']) assert.equal(r(p,true,opts,false,false),'copy')
  for(const p of ['guangya','pan115','feijipan','tianyi','ctfile','lanzou','ilanzou','wopan','weiyun']) {
    assert.equal(r(p,true,opts,true,false),'direct')
  }
  assert.equal(r('quark',false,opts,true,false),'login')
  assert.equal(r('uc',false,opts,true,false),'direct')
  assert.equal(r('baidu',true,opts,true,true),'direct')
  opts.temporaryShares=false
  assert.equal(r('quark',true,opts,true,false),'direct')
  assert.equal(r('aliyun',true,opts,false,false),'disabled')
})

test('one Quark tap relists, restores one file, uses the confirmed private fid for self-transfer and enqueues only once',async()=>{
  const s=await environment()
  await s.run()
  const [row]=s.Queue.all()
  assert.ok(row,JSON.stringify([s.panel.batchMessage,s.events]))
  assert.equal(row.rangeLanes,64)
  assert.equal(row.fast,true)
  assert.equal(row.platform,'quark')
  assert.equal(row.owner,'local-x')
  assert.equal(row.temporary,s.before[0].id)
  assert.equal(s.before[0].copy,'')
  assert.deepEqual(s.save.fid_list,['remote'])
  assert.deepEqual(s.save.fid_token_list,['grant'])
  assert.equal(s.save.stoken,token)
  assert.equal(s.messages.length,1)
  const [{conversation_id,conversation_type,file_list}]=s.messages[0].conversations
  assert.deepEqual([conversation_id,conversation_type,file_list[0].fid],['mine',3,'private'])
  assert.deepEqual(s.content,{fids:['private'],token:'fast-token'})
  assert.equal(s.events.filter(e=>e==='reserve').length,1)
  assert.doesNotMatch(s.stored()+s.files.get(dir+'queue.json'),/secret-share|test-code|onlyme|synthetic|fast-token|private-ticket|https:|user-x/)
  assert.doesNotMatch(s.stored(),/private|sample\.hap/)
  await s.sweep()
  assert.deepEqual(s.removed,[])
  s.files.set(s.Queue.path(row),{length:size})
  s.Queue.checkFile(row)
  assert.equal(row.phase,s.Phase.Done)
  await s.sweep()
  assert.deepEqual(s.removed,[])
  s.Queue.save()
  s.active='other'
  await s.sweep()
  assert.deepEqual(s.removed,[])
  s.active='local-x'
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'])
  assert.equal(s.stored(),'[]')
  assert.equal(s.dirs.get('0')[0].fid,'created1')
})

test('guest tap goes to login and explicit denial stops before creating a directory',async()=>{
  const s=await environment()
  s.active=''
  await s.run()
  assert.equal(s.login,true)
  assert.deepEqual(s.events,[])
  for(const flag of ['deny','noSave']){
    const d=await environment()
    d[flag]=true
    await d.run()
    assert.equal(d.Queue.all().length,0,JSON.stringify(d.events))
    assert.equal(d.events.includes('file'),false)
  }
})

test('reservation write failure releases only the confirmed copy and does not leave an unusable job',async()=>{
  const s=await environment()
  s.diskFull=true
  await s.run()
  assert.equal(s.Queue.all().length,0)
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'],JSON.stringify([s.panel.batchMessage,s.events]))
  assert.equal(s.events.includes('remove-task'),true)
})

test('a preview retains the original until release, never sends a fast-transfer message and never queues a download',async()=>{
  const s=await environment()
  await s.panel.preview(selected)
  assert.ok(s.opened,JSON.stringify([s.error,s.events]))
  assert.equal(s.messages.length,0)
  assert.equal(s.Queue.all().length,0)
  await s.sweep()
  assert.deepEqual(s.removed,[])
  s.opened.at(-1)()
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'])
})

test('unexpected directory contents stop background retries and expose only the owning account’s exact directory', async()=>{
  const s=await environment()
  await s.run()
  const [job]=s.Queue.all()
  const copies=s.TemporaryCopies
  assert.deepEqual(copies.reviews(),[])
  const folder=s.dirs.get('created2')
  folder.push({fid:'mine',file_name:'my-other.txt',dir:false,size:15,pdir_fid:'created2'})
  s.files.set(s.Queue.path(job),{length:size})
  s.Queue.checkFile(job)
  s.Queue.save()
  await s.sweep()
  assert.deepEqual(s.removed,[])
  const [review]=copies.reviews()
  assert.equal(review.id,job.temporary)
  assert.match(review.path,/^文析助手临时转存\/tr_/)
  assert.doesNotMatch(JSON.stringify(review),/sample|my-other|private|user-x|local-x|ticket/)
  const previous=s.events.length
  await s.sweep()
  assert.equal(s.events.length,previous)
  s.active='other'
  assert.deepEqual(copies.reviews(),[])
  assert.equal(copies.recheck(review.id),false)
  s.active='local-x'
  const drive=new s.Personal('quark',undefined,cookie)
  const path=await copies.locate(review.id,'quark',drive,()=>true)
  assert.deepEqual(path.map(f=>f.id),['created1','created2'])
  await assert.rejects(copies.locate(review.id,'uc',drive,()=>true))
  await assert.rejects(copies.locate(review.id,'quark',drive,()=>false))
  const original=s.dirs.get('created1')[0]
  s.dirs.get('created1')[0]={...original,fid:'another'}
  await assert.rejects(copies.locate(review.id,'quark',drive,()=>true))
  s.dirs.get('created1')[0]=original
  assert.deepEqual(s.removed,[])
  folder.pop()
  assert.equal(copies.recheck(review.id),true)
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'])
  assert.deepEqual(copies.reviews(),[])
  drive.close()
})

test('suspending after the restore POST must never repeat it on episode resume or retry', async()=>{
  const second={...selected,name:'show.02.mp4'}
  const first={...selected,name:'show.01.mp4',id:'earlier'}
  const s=await environment(second)
  const player=['core/Links.ts','cloud/FolderPlaylist.ets','media/FolderCaptions.ets','cloud/SharePlayback.ets']
    .map(source).join('\n')
  const attach=new Function('extension','mimeOf','Options','ShareSession','ShareDownload','AccountStore',
    stripTypeScriptTypes(player,{mode:'transform'})+'\nreturn sharePlayback')(
      extension,mimeOf,s.Options,s.ShareSession,s.ShareDownload,s.store)
  const group=attach(s.link,[],[first,second],first,{owner:s.active,lease:{release(){}}},new s.Options())
  const next=group.folder.episode(1)
  await assert.rejects(next.refresh(()=>true, cancel=>{s.onSave=cancel}))
  s.onSave=undefined
  await assert.rejects(next.refresh(()=>true),/未确认/)
  group.release()
  assert.equal(s.events.filter(k=>k==='share/sharepage/save').length,1)
  assert.equal(s.dirs.get('created1').length,1)
  assert.equal(s.messages.length,0)
  await s.sweep()
  assert.deepEqual(s.removed,[])
})

test('a denied Quark personal file never starts an ordinary transfer or a self transfer',async()=>{
  for (const block of ['file','directory','outer','direct','response']) {
    const s=await environment()
    s.block=block
    if(['direct','response'].includes(block))s.Queue.options().quarkFast=false
    await s.run()
    assert.equal(s.Queue.all().length,0,block)
    assert.equal(s.messages.length,0,block)
    if(!['direct','response'].includes(block)) assert.ok(!s.events.includes('file/download'))
  }
})

test('a failed journal commit keeps a confirmed task removal pending until the next durable write',async()=>{
  const s=await environment()
  s.Queue.options().driveConnections=1
  await s.run()
  const [job]=s.Queue.all()
  s.receiptFull=true
  await s.Queue.remove(job)
  assert.match(s.Queue.cleanupWarning,/临时/)
  assert.equal(s.Queue.all().length,0)
  await s.sweep()
  assert.deepEqual(s.removed,[])
  s.receiptFull=false
  s.Queue.save()
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'])
  assert.equal(s.stored(),'[]')
  assert.equal(s.Queue.cleanupWarning,'')
})

test('a login challenge resumes a read, never a selection that already submitted a write',async()=>{
  for(const [operation,at] of [['download','task'],['download','chat/conv/file/acquire_dl_token'],['preview','task']]){
    const s=await environment()
    s.expireAt=at
    if(operation==='download')await s.run()
    else await s.panel.preview(selected)
    assert.equal(s.login,true,operation+' '+at)
    assert.deepEqual(s.replay,[[],undefined])
    assert.equal(s.events.filter(x=>x==='share/sharepage/save').length,1)
    assert.equal(s.messages.length,at==='task'?0:1)
  }
})

test('a replaced Quark parent or task folder is never used for save, self messaging or cleanup',async()=>{
  for(const at of [1,2]){
    const s=await environment()
    s.wrongDirectory=at
    await s.run()
    await s.sweep()
    assert.equal(s.Queue.all().length,0)
    assert.equal(s.messages.length,0)
    assert.ok(!s.events.includes('share/sharepage/save'))
    assert.deepEqual(s.removed,[])
  }
})
