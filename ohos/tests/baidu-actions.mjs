// Synthetic personal file, no network or account. Follow the same tap through
// the page, its disposable reader, playback renewal and the download resolver.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const read = name => readFileSync(new URL('../entry/src/main/ets/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const page = read('cloud/CloudPanel.ets')
const method = name => {
  const start = page.search(new RegExp('^  private (?:async )?'+name+'\\(', 'm'))
  assert.ok(start>=0,name)
  return page.slice(start,page.indexOf('\n  }',start)+4)
}
const code = ['core/Providers.ts','media/MediaFormat.ts','core/Links.ts','cloud/Files.ts','cloud/Capabilities.ts',
  'cloud/Personal.ets','cloud/Original.ets','cloud/PreviewDownload.ets'].map(read).join('\n')+
  '\nconst withCloudProgress = folder => folder\nclass Panel {\n'+['preview','previous'].map(method).join('\n')+'\n}'
const create = new Function('CookieDrive','DriveLogin','AccountStore','ShareSession','Queue',
  stripTypeScriptTypes(code,{mode:'transform'})+';return {Personal,Panel,originalFile,downloadRefresh,previewDownload}')

const file = { id:'/offline.mp4',grant:'23456789012345678',bytes:64000,name:'offline.mp4',
  folder:false,download:'',modified:121 }
const link = {platform:'baidu',label:'百度网盘',name:'',url:'https://pan.baidu.com/',code:''}
function fixture() {
  const s={calls:[],events:[],clients:[],failed:[],active:true}
  class CookieDrive {
    constructor(){s.clients.push(this)}
    close(){this.closed=true}
    async list(){return [{...file}]}
    async direct(row,owner='',video=false) {
      s.calls.push([row.id,owner,video])
      if(s.wait)await s.wait
      return {url:'https://d.pcs.baidu.com/'+(video?'movie':'raw'),headers:{},bytes:row.bytes}
    }
  }
  class ShareSession {cancel(){} usesAccount(){return false}}
  const store={watching:()=>()=>s.active,ownerId:()=> 'local',downloadId:()=> 'local',expired:()=>false}
  const login={expired:()=>false}
  const api=create(CookieDrive,login,store,ShareSession,{document:(p,owner,hint)=>s.document?.(p,owner,hint)})
  const account=()=>new api.Personal('baidu',undefined,'fixture')
  login.open=async()=>Object.assign(account(),{connect:async()=>{}})
  const panel=Object.assign(new api.Panel(),{link,stack:[],account:account(),drive:true,openedDocuments:new WeakMap(),folderStamp:0,
    mediaFolder:()=>undefined,onMedia:(...args)=>s.events.push(args),failure:e=>s.failed.push(e.message)})
  return {api,s,panel}
}

test('a Baidu personal video tap and retry select the media route, while download always uses the original',async()=>{
  const {s,panel,api}=fixture()
  await panel.preview(file)
  assert.deepEqual(s.failed,[])
  assert.equal(s.events.length,1)
  assert.equal(s.events[0][0],'https://d.pcs.baidu.com/movie')
  assert.equal((await s.events[0][6](()=>true)).url,s.events[0][0])
  let originals=0
  panel.downloadBatch=async ([selected])=>{
    originals++
    const src=await api.originalFile('baidu',selected,undefined,panel.account)
    assert.equal(src.url,'https://d.pcs.baidu.com/raw')
    return true
  }
  assert.equal(await s.events[0][9](-1),true)
  assert.equal(await s.events[0][9](-1),true)
  assert.equal(originals,1)
  const item=await api.originalFile('baidu',file,undefined,panel.account)
  assert.equal(item.url,'https://d.pcs.baidu.com/raw')
  const source=await api.downloadRefresh(link,file,[],true,true,'local')(()=>true)
  assert.equal(source.url,item.url)
  const again=await api.downloadRefresh(link,file,[],true,true,'local','',true)(()=>true)
  assert.equal(again.url,s.events[0][0])
  assert.ok(s.calls.every(row=>!row[1]))
})

test('original action follows the actual playlist index, blocks stale accounts and ignores repeated taps',async()=>{
  const {api}=fixture()
  const rows=[file,{...file,id:'/other',grant:'23456789012345679'}]
  const selected=[]
  let active=true
  const folder={items:rows,initial:1,episode:n=>({sourceIndex:n===0?1:0,title:file.name,bytes:file.bytes})}
  const save=api.previewDownload({first:file,rows,folder,valid:()=>active,download:async row=>{
    selected.push(row.id)
    return true
  }})
  assert.equal(await save(2),false)
  assert.equal(await save(-1),false)
  assert.deepEqual(await Promise.all([save(0),save(0)]),[true,false])
  assert.equal(await save(0),true)
  assert.equal(await save(1),true)
  active=false
  assert.equal(await save(0),false)
  assert.deepEqual(selected,[rows[1].id,file.id])
})

test('back during a Baidu opening cancels its request and keeps the browsing account and next file alive',async()=>{
  const {s,panel}=fixture()
  let resume
  s.wait=new Promise(resolve=>{resume=resolve})
  const old=panel.preview(file)
  await new Promise(r=>setImmediate(r))
  assert.equal(panel.pending,true)
  assert.equal(panel.batchMessage,undefined)
  assert.equal(panel.previous(),true)
  assert.equal(s.clients[0].closed,undefined)
  assert.equal(s.clients[1].closed,true)
  assert.equal(panel.batchMessage,undefined)
  s.wait=undefined
  await panel.preview({...file,name:'report.pdf',id:'/report.pdf'})
  resume()
  await old
  assert.deepEqual(s.failed,[])
  assert.deepEqual(s.events.map(e=>[e[1],e[2],e[0]]),[['report.pdf',true,'https://d.pcs.baidu.com/raw']])
  assert.equal(panel.pending,false)
})

// Drive the actual NavDestination callbacks and the panel's provider resolver.
// Merely tapping a file cannot begin a network request before onShown.
function routed() {
  const fixtureState = fixture()
  const { panel } = fixtureState
  const source = read('pages/Index.ets')
  const home = ['prepareFile','loadFile','play','go','shown','syncRoute','routeBack'].map(name => {
    const start = source.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
    assert.notEqual(start, -1, name)
    return source.slice(start, source.indexOf('\n  }', start)+4)
  }).join('\n')
  const Page = new Function(stripTypeScriptTypes('class Page {\n' + home + '\n}', {mode:'transform'})+';return Page')()
  const names = ['cloud']
  const index = Object.assign(new Page(), { page:'cloud', mediaUrl:'', openRevision:1,
    routes:{ getAllPathName:()=>names.slice(), pushPathByName:name=>names.push(name), pop:()=>names.pop() } })
  panel.onPrepareMedia=(...args)=>index.prepareFile(...args)
  panel.onMedia=(url,title,preview,headers,bytes,valid,refresh,folder,release,original,receipt)=>{
    index.play(url,title,preview,headers,bytes,valid,refresh,undefined,folder,release,original,receipt)
  }
  return { ...fixtureState,index,names }
}

test('tap routes immediately, resolver runs once on the destination, retry stays on it', async () => {
  const {s,panel,index,names}=routed()
  const opened=panel.preview(file)
  assert.deepEqual(names,['cloud','media'])
  assert.equal(index.mediaTitle,file.name)
  assert.equal(index.preparingMedia,true)
  assert.equal(panel.pending,undefined)
  assert.equal(s.calls.length,0)
  await opened
  s.wait={then:(_resolve,reject)=>reject(new Error('private provider response'))}
  index.shown('media')
  index.shown('media')
  await new Promise(r=>setImmediate(r))
  assert.equal(s.calls.length,1)
  assert.ok(index.openProblem)
  assert.doesNotMatch(index.openProblem,/private/)
  assert.equal(index.preparingMedia,true)
  assert.deepEqual(s.failed,[])
  s.wait=undefined
  await index.loadFile()
  assert.equal(s.calls.length,2)
  assert.equal(index.mediaUrl,'https://d.pcs.baidu.com/movie')
  assert.equal(index.preparingMedia,false)
  assert.deepEqual(names,['cloud','media'])
})

test('back before first frame and during resolve both invalidate the previous cloud route', async () => {
  const {s,panel,index,names}=routed()
  await panel.preview(file)
  index.routeBack('media')
  index.syncRoute()
  index.shown('media')
  assert.equal(s.calls.length,0)
  let resume
  s.wait=new Promise(resolve=>{resume=resolve})
  await panel.preview(file)
  index.shown('media')
  await new Promise(r=>setImmediate(r))
  assert.equal(s.calls.length,1)
  index.routeBack('media')
  assert.equal(s.clients[1].closed,true)
  assert.equal(s.clients[0].closed,undefined)
  index.syncRoute()
  s.wait=undefined
  await panel.preview({...file,name:'report.pdf',id:'/report.pdf'})
  assert.equal(index.preview,true)
  assert.equal(s.calls.length,1)
  index.shown('media')
  await new Promise(r=>setImmediate(r))
  resume()
  await new Promise(r=>setImmediate(r))
  assert.equal(index.mediaTitle,'report.pdf')
  assert.equal(index.mediaUrl,'https://d.pcs.baidu.com/raw')
  assert.equal(index.openProblem,'')
  assert.deepEqual(names,['cloud','media'])
})

test('a previously verified personal document opens the selected local original without requesting a new CDN link',async()=>{
  const {s,panel}=fixture()
  const row={...file,name:'report.pdf',id:'/report.pdf'}
  s.document=(platform,owner,hint)=>{
    assert.deepEqual([platform,owner,hint.file,hint.path],['baidu','local',row,[]])
    return {read:()=>({state:'ready',path:'/app/selected-original.pdf',total:row.bytes})}
  }
  await panel.preview(row)
  assert.equal(s.calls.length,0)
  assert.equal(s.events.length,1)
  // Only the live queue receipt may supply a path, including for external viewers.
  assert.equal(s.events[0][0],'')
  assert.equal(s.events[0][10].read().path,'/app/selected-original.pdf')
  assert.equal(s.events[0][2],true)
  assert.equal(s.events[0][9],undefined)
})

test('a large document opens its metadata before any ticket and follows only the current row in a share',async()=>{
  for(const personal of [false,true]){
    const {s,panel}=fixture()
    const row={...file,name:'report.pdf',id:'/report.pdf',bytes:45*1024*1024}
    panel.visible=[row]
    if(!personal){
      panel.drive=false
      panel.account=undefined
      panel.session={fork(){assert.fail('metadata must not start a transfer')}}
    }
    let saved=0
    panel.downloadBatch=async (files,login,groups,chooseFolder,document)=>{
      assert.equal(files[0],row)
      assert.equal(chooseFolder,false)
      saved++
      document.read=()=>({state:'running',received:6,total:row.bytes})
      return true
    }
    await panel.preview(row)
    assert.equal(s.calls.length,0)
    const turn=s.events[0],receipt=turn[10]
    assert.equal(turn[0],'')
    assert.equal(turn[4],row.bytes)
    assert.equal(saved,0)
    assert.equal(await turn[9](-1,receipt),true)
    await panel.preview(row)
    assert.equal(s.events[1][10],receipt)
    assert.equal(s.events[1][9],undefined)
    assert.equal(saved,1)
    panel.folderStamp++
    await panel.preview(row)
    assert.notEqual(s.events[2][10],receipt)
    assert.equal(await turn[9](-1,receipt),false)
    await panel.preview({...row})
    assert.notEqual(s.events[3][10],s.events[2][10])
    assert.equal(s.calls.length+saved,1)
  }
})
