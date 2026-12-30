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
const create = new Function('CookieDrive','DriveLogin','AccountStore','ShareSession',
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
  const api=create(CookieDrive,login,store,ShareSession)
  const account=()=>new api.Personal('baidu',undefined,'fixture')
  login.open=async()=>Object.assign(account(),{connect:async()=>{}})
  const panel=Object.assign(new api.Panel(),{link,stack:[],account:account(),drive:true,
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
  assert.ok(panel.batchMessage)
  assert.equal(panel.previous(),true)
  assert.equal(s.clients[0].closed,undefined)
  assert.equal(s.clients[1].closed,true)
  assert.equal(panel.batchMessage,'')
  s.wait=undefined
  await panel.preview({...file,name:'report.pdf',id:'/report.pdf'})
  resume()
  await old
  assert.deepEqual(s.failed,[])
  assert.deepEqual(s.events.map(e=>[e[1],e[2],e[0]]),[['report.pdf',true,'https://d.pcs.baidu.com/raw']])
  assert.equal(panel.pending,false)
})
