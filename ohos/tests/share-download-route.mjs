// Device APIs and the network are synthetic. Execute the real tap, share
// relisting, provider operations, owner binding, queue commit and cleanup.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { createHash, randomUUID } from 'node:crypto'
import {extension, mimeOf, filePreviewCategory, textDocumentName, INLINE_DOCUMENT_LIMIT} from '../entry/src/main/ets/media/MediaFormat.ts'
import { stripTypeScriptTypes } from 'node:module'

const source = name => readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const modules = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/ContentLinks.ts',
  'cloud/drives/Protocol.ts','cloud/Capabilities.ts','cloud/Restore.ts','cloud/QuarkFast.ets','cloud/Personal.ets',
  'cloud/ShareSession.ets','cloud/Original.ets','cloud/TemporaryDownload.ts','cloud/TemporaryBook.ts',
  'cloud/FolderPlaylist.ets','media/FolderCaptions.ets','cloud/SharePlayback.ets',
  'cloud/TemporaryCopies.ets','cloud/ShareDownload.ets','cloud/PreviewDownload.ets','transfers/TransferModel.ts','transfers/Folder.ts',
  'transfers/DownloadSource.ets','transfers/Queue.ets'].map(source).join('\n')
const page = source('cloud/CloudPanel.ets')
const panel = ['finishScan','stopBatch','downloadBatch','preview'].map(key => {
  const start=page.search(new RegExp('^  private (?:async )?'+key+'\\(','m'))
  assert.ok(start>=0)
  return page.slice(start,page.indexOf('\n  }',start)+4)
}).join('\n')
const factory = new Function('AccountStore','DriveLogin','accountCookie','rcp','fs','hash','util','request',
  'setTimeout','clearTimeout','touchFeedback','canList','WifiAccess','DriveRanges','extension','mimeOf','filePreviewCategory','textDocumentName','INLINE_DOCUMENT_LIMIT','DownloadDestination',
  stripTypeScriptTypes(modules+'\nconst withCloudProgress = folder => folder\nclass Panel {\n'+panel+'\n}',{mode:'transform'})+
  '\nreturn {Queue,Options,Phase,TemporaryCopies,ShareSession,ShareDownload,shareRoute,Personal,Panel}')
const cookie = '__pus=onlyme; __puus=synthetic'
const ctx={filesDir:'/app'}
const dir = '/app/transfers/'
const token='secret-share-ticket'
const size=330543057
const selected={id:'remote',name:'sample.hap',bytes:size,folder:false,download:''}
async function environment(item=selected, platform='quark'){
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
        case 'member':data={};break
        case '/account/info':data={uid:s.user};break
        case 'share/sharepage/token':data={stoken:token};break
        case 'transfer_share/detail':
        case 'share/sharepage/detail':data={list:(s.episodes??[item]).map(row=>({
          fid:row.id,size:row.bytes,file_name:row.name,share_fid_token:'grant',
          allow_download:!s.deny,allow_save:!s.noSave,dir:false}))};break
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
          const row=(s.episodes??[item]).find(row=>row.id===body.fid_list[0])
          s.restores??=[]
          s.restores.push(row.id)
          s.savedId=s.episodes?'private-'+body.to_pdir_fid:'private'
          s.before=JSON.parse(s.files.get(dir+'temporary-copies.json'))
          s.dirs.get(body.to_pdir_fid).push({fid:s.savedId,file_name:row.name,dir:false,allow_download:s.block!=='file',size:row.bytes,pdir_fid:body.to_pdir_fid})
          s.onSave?.()
          data={task_id:'save'}
          break
        }
        case 'task':data={task_id:'save',status:2,save_as:{save_as_top_fids:[s.savedId]}};break
        case 'chat/conv/list':data={conversations:[{conversation_type:3,conversation_id:'mine'}]};break
        case 'chat/conv/msg/list':data={msgs:[]};break
        case 'chat/conv/msg/batch_send':
          s.messages.push(body);data={send_msg_list:[{conversation_id:'mine',store_msg_id:'msg1'}]};break
        case 'chat/conv/file/acquire_dl_token':data={token:'fast-token'};break
        case 'file/download':
          if(body.fids[0]==='remote'){
            s.guestHeader=headers.Cookie
            s.guestBody=body
            if(s.rateLimit)return {statusCode:429,toString:()=>''}
            data=s.emptyGuest?[]:[{fid:s.wrongGuest?'other':'remote',allow_download:s.block!=='guest',size,
              download_url:'https://cdn.drive.'+platform+'.cn/content?ticket=guest-ticket'}]
            if (s.guestReply) {
              const result=s.guestReply(data)
              return {statusCode:s.guestStatus??200,toString:()=>JSON.stringify(result)}
            }
            break
          }
          s.content=body
          data=[{fid:s.episodes?body.fids[0]:'private',allow_download:s.block!=='direct',size,download_url:'https://cdn.drive.quark.cn/content?ticket=private-ticket'}]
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
  const api=factory(store,login,async()=>{s.accountReads=(s.accountReads??0)+1;return cookie},rcp,fs,hash,util,{agent},
    fn=>{if (fn.length===1) queueMicrotask(fn);else s.timers.add(fn);return fn},fn=>s.timers.delete(fn),()=>s.events.push('vibrate'),
    ()=>false,{unmetered:()=>true},class{},extension,mimeOf,filePreviewCategory,textDocumentName,INLINE_DOCUMENT_LIMIT,
    {choose:async()=>s.directory, same:(a,b)=>a.uri===b.uri, release:async()=>{}})
  const {Queue,Phase,TemporaryCopies,ShareSession,Panel}=api
  Queue.schedule=()=>{}
  Queue.start=async row=>{row.phase=Phase.Paused}
  await Queue.init(ctx)
  TemporaryCopies.init(ctx)
  const link={platform,url:platform==='uc'?'https://drive.uc.cn/s/example':'https://pan.quark.cn/s/example',
    name:'',label:platform==='uc'?'UC 网盘':'夸克网盘',code:'test-code'}
  const panel=Object.assign(new Panel(),{link,stack:[],openedDocuments:new WeakMap(),folderStamp:0,session:new ShareSession(link),toast:v=>s.toasts.push(v),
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
  assert.equal(r('quark',false,opts,true,false),'direct')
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

test('public Quark and UC files start in one tap without reading the selected browser login',async()=>{
  for(const platform of ['quark','uc'])for(const signed of [false,true]){
    const s=await environment(selected,platform)
    if(!signed) s.active=''
    const settings=s.Queue.options()
    if(platform==='uc')settings.ucGuest=signed
    else settings.quarkGuest=signed
    await s.run()
    const rows=s.Queue.all()
    assert.equal(rows.length,1,JSON.stringify([platform,signed,s.panel.batchMessage,s.events]))
    assert.equal(s.login,false)
    assert.equal(rows[0].owner??'','')
    assert.equal(s.guestHeader,undefined)
    assert.equal(s.accountReads??0,0)
    assert.equal(s.guestBody.stoken,token)
    assert.deepEqual(s.guestBody.fids_token,['grant'])
    assert.equal(s.events.filter(v=>v==='file/download').length,1)
    assert.equal(s.events.includes('file'),false)
    assert.equal(s.messages.length,0)
    assert.doesNotMatch(s.files.get(dir+'queue.json'),/onlyme|secret-share-ticket|guest-ticket/)
  }
})

test('a guest login limitation can switch to a selected account exactly once',async()=>{
  for(const signed of [false,true])for(const mode of ['challenge','empty']){
    const s=await environment()
    if(!signed)s.active=''
    s.Queue.options().quarkGuest=signed
    if(mode==='challenge')s.expireAt='file/download'
    else s.emptyGuest=true
    await s.run()
    assert.equal(s.login,!signed,JSON.stringify([mode,signed,s.events]))
    assert.equal(s.events.filter(v=>v==='share/sharepage/save').length,signed?1:0)
    assert.equal(s.Queue.all().length,signed?1:0)
    if(signed)assert.ok(s.events.indexOf('file/download')<s.events.indexOf('file'))
    else assert.equal(s.events.includes('file'),false)
  }
})

test('a refreshed public denial, mismatch or rate limit never turns into a private save',async()=>{
  for(const mode of ['denied','wrongGuest','rateLimit']){
    const s=await environment()
    s.Queue.options().quarkGuest=true
    if(mode==='denied')s.block='guest'
    else s[mode]=true
    await s.run()
    assert.equal(s.login,false)
    assert.equal(s.events.includes('file/download'),true)
    assert.equal(s.events.includes('/account/info'),false)
    assert.equal(s.events.includes('file'),false)
    assert.equal(s.Queue.all().length,0)
  }
})

test('an ambiguous guest ticket or conflicting challenge cannot trigger a private save',async()=>{
  for(const platform of ['quark','uc']) for(const [status,reply] of [
    [200,data=>({code:0,status:200,data:[...data,{...data[0],fid:'other'}]})],
    [200,data=>({code:0,data:[...data,{...data[0],allow_download:false}]})],
    [200,()=>({code:0,data:{}})], [200,()=>({status:200})], [200,()=>({data:[]})],
    [200,()=>({code:0,success:false,data:[]})], [200,()=>({code:0,allow_save:false,data:[]})],
    [200,()=>({code:429,status:403})], [200,()=>({code:401,status:429})],
    [200,()=>({code:14001,status:403})], [200,()=>({code:41020,status:401})],
    [200,()=>({code:500,status:403})], [200,()=>({code:401,status:500})],
    [200,data=>({code:401,status:200,data:[{...data[0],allow_download:false}]})],
    [200,data=>({code:401,status:200,data})],
    [403,()=>({allow_download:false})], [401,()=>({data:{can_download:0}})],
    [403,()=>({code:429})], [401,()=>({code:14001})]
  ]) {
    const s=await environment(selected,platform)
    if(platform==='uc') s.Queue.options().ucGuest=true
    else s.Queue.options().quarkGuest=true
    s.guestStatus=status
    s.guestReply=reply
    await s.run()
    assert.ok(s.events.includes('file/download'))
    assert.equal(s.accountReads??0,0,platform+' '+status+' '+reply)
    assert.equal(s.login,false)
    assert.equal(s.events.includes('file'),false)
    assert.equal(s.events.includes('share/sharepage/save'),false)
    assert.equal(s.messages.length,0)
    assert.equal(s.Queue.all().length,0)
  }
})

test('unambiguous guest challenges allow exactly one fallback and account ticket renewal stays direct',async()=>{
  for(const [status,reply] of [[403,{code:403}],[200,{code:'31001',status:'200'}],
    [200,{code:23018,data:null}],[200,{status:401,data:[]}],[200,{status:200,code:'0',data:[]}]]) {
    const s=await environment()
    s.Queue.options().quarkGuest=true
    s.guestStatus=status
    s.guestReply=()=>reply
    await s.run()
    assert.equal(s.events.filter(k=>k==='share/sharepage/save').length,1,JSON.stringify(reply))
    assert.equal(s.Queue.all().length,1)
  }
  for(const platform of ['quark','uc']) {
    const s=await environment(selected,platform)
    s.Queue.options().temporaryShares=false
    let turn=0
    s.guestReply=data=>++turn===1?{code:41020,status:200}:{code:0,status:200,data}
    await s.run()
    assert.equal(turn,2)
    assert.ok(s.guestHeader)
    assert.equal(s.Queue.all()[0].owner,s.active)
    assert.equal(s.events.includes('file'),false)
    assert.equal(s.messages.length,0)
  }
})

test('explicit denial stops before creating a directory',async()=>{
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
  s.opened[8]()
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'])
})

test('closing a preview during reservation keeps a single copy until verified queue completion',async()=>{
  const s=await environment()
  await s.panel.preview(selected)
  const release=s.opened[8], save=s.opened[9]
  // The service updates a directory's mtime after its child appears.
  s.dirs.get('0')[0].updated_at=1670000000
  s.dirs.get('created1')[0].updated_at=1670000001
  const pending=save(-1)
  release()
  release()
  assert.equal(await pending,true)
  assert.equal(await save(-1),true)
  const [row]=s.Queue.all()
  assert.equal(row.temporary,s.before[0].id)
  assert.equal(row.fast,true)
  assert.equal(s.events.filter(v=>v==='share/sharepage/save').length,1)
  assert.equal(s.events.filter(v=>v==='reserve').length,1)
  assert.equal(s.messages.length,1)
  await s.sweep()
  assert.deepEqual(s.removed,[])
  s.files.set(s.Queue.path(row),{length:size})
  s.Queue.checkFile(row)
  s.Queue.save()
  await s.sweep()
  assert.deepEqual(s.removed,['private','created2'])
})

test('returning to an episode pinned by its download reopens the original copy without another restore',async()=>{
  const first={...selected,name:'show.01.mp4',id:'earlier'}
  const second={...selected,name:'show.02.mp4'}
  const s=await environment(first)
  s.episodes=[first,second]
  s.panel.visible=s.episodes
  s.panel.listingCurrent=()=>true
  await s.panel.preview(first)
  assert.ok(s.opened,s.error)
  const folder=s.opened[7],release=s.opened[8],save=s.opened[9]
  const original=s.savedId
  assert.equal(await save(0),true)
  const [job]=s.Queue.all()
  assert.equal(job.phase,s.Phase.Paused)
  await folder.episode(1).refresh(()=>true)
  assert.notEqual(s.content.fids[0],original)
  await s.sweep()
  assert.ok(!s.removed.includes(original))
  await folder.episode(0).refresh(()=>true)
  assert.deepEqual(s.restores,[first.id,second.id])
  assert.deepEqual(s.content.fids,[original])
  assert.equal(await save(0),true)
  assert.equal(s.Queue.all().length,1)
  assert.equal(s.messages.length,1)
  release()
  await s.sweep()
  assert.ok(!s.removed.includes(original))
  s.files.set(s.Queue.path(job),{length:size})
  s.Queue.checkFile(job)
  s.Queue.save()
  await s.sweep()
  assert.equal(s.removed.filter(id=>id===original).length,1)
})

test('a preview whose original or account changed never triggers a new transfer',async()=>{
  for(const mode of ['account','file','folder','owner-release']){
    const s=await environment()
    await s.panel.preview(selected)
    if(mode==='account')s.active='different'
    if(mode==='file')s.dirs.get('created2')[0].size++
    if(mode==='folder')s.dirs.get('created1')[0].fid='replaced'
    if(mode==='owner-release')s.opened[8]()
    assert.equal(await s.opened[9](-1).catch(()=>false),false,mode)
    assert.equal(s.messages.length,0)
    assert.equal(s.Queue.all().length,0)
    assert.equal(s.events.filter(v=>v==='share/sharepage/save').length,1)
    s.opened[8]()
  }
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
  const attach=new Function('extension','mimeOf','filePreviewCategory','Options','ShareSession','ShareDownload','AccountStore',
    stripTypeScriptTypes(player,{mode:'transform'})+'\nreturn sharePlayback')(
      extension,mimeOf,filePreviewCategory,s.Options,s.ShareSession,s.ShareDownload,s.store)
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

test('guest renewals stay anonymous across preview and queue even when a local account is selected',async()=>{
  for(const platform of ['quark','uc']) for(const signed of [false,true]){
    const s=await environment(selected,platform)
    if(!signed) s.active=''
    s.Queue.options()[platform==='uc'?'ucGuest':'quarkGuest']=true
    await s.panel.preview(selected)
    assert.ok(s.opened,s.error)
    const renew=s.opened[6]
    assert.equal(typeof renew,'function')
    assert.equal(s.accountReads??0,0)
    const source=await renew(()=>true)
    assert.ok(source.url.includes('guest-ticket'))
    assert.equal(s.accountReads??0,0)
    assert.equal(s.guestHeader,undefined)
    assert.equal(s.events.filter(k=>k==='file/download').length,2)
    assert.equal(s.events.includes('share/sharepage/save'),false)
    assert.equal(s.messages.length,0)
    s.active='other'
    await assert.rejects(renew(()=>true))
    assert.equal(s.events.filter(k=>k==='file/download').length,2)
  }
})

test('a long press download and a prompt preview of the same shared document bind one queue item',async()=>{
  for(const choose of [false,true]){
    const row={...selected,name:'notes.pdf'}
    const s=await environment(row)
    const model=s.panel
    if(choose)s.directory={id:randomUUID(),label:'chosen',ino:'2395',uri:'file://docs/chosen'}
    const adding=model.downloadBatch([row],false,[],choose)
    await model.preview(row)
    const displayed=s.opened
    assert.equal(await adding,true,model.batchMessage)
    assert.ok(displayed)
    assert.equal(displayed[0],'')
    assert.equal(displayed[9],undefined)
    const receipt=displayed[10]
    assert.ok(receipt.read())
    await model.preview(row)
    assert.equal(s.opened[10],receipt)
    assert.equal(s.opened[9],undefined)
    assert.equal(s.events.filter(v=>v==='share/sharepage/save').length,1)
    assert.equal(s.Queue.all().length,1)
    assert.deepEqual(s.toasts,['已加入下载列表'])
  }
})

test('reopening a temporary-copy preview while its download commits does not replay a restore',async()=>{
  const row={...selected,name:'notes.pdf',exactBytes:false}
  const s=await environment(row)
  await s.panel.preview(row)
  assert.ok(s.opened,s.error)
  const original=s.opened, receipt=original[10]
  const adding=original[9](-1,receipt)
  original[8]()
  assert.equal(receipt.pending,true)
  await s.panel.preview(row)
  assert.equal(s.opened[10],receipt)
  assert.equal(s.opened[9],undefined)
  assert.equal(await s.panel.downloadBatch([row]),false)
  assert.equal(await adding,true)
  assert.equal(receipt.pending,false)
  assert.ok(receipt.read())
  assert.equal(s.events.filter(v=>v==='share/sharepage/save').length,1)
  assert.equal(s.Queue.all().length,1)
})

test('cancelling a different destination leaves the prior verified document bound to the row',async()=>{
  const row={...selected,name:'notes.pdf'}
  const s=await environment(row)
  assert.equal(await s.panel.downloadBatch([row]),true)
  const prior=s.panel.openedDocuments.get(row).receipt
  assert.equal(await s.panel.downloadBatch([row],false,[],true),false)
  assert.equal(s.panel.openedDocuments.get(row).receipt,prior)
  await s.panel.preview(row)
  assert.equal(s.opened[10],prior)
  assert.equal(s.events.filter(v=>v==='share/sharepage/save').length,1)
  assert.equal(s.Queue.all().length,1)
  assert.deepEqual(s.toasts,['已加入下载列表'])
})
