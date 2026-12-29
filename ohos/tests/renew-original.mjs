// Only synthetic listings and expired links. No actual file or credential.
import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
const code=readFileSync(new URL('../entry/src/main/ets/cloud/Original.ets',import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const build=new Function('ShareSession','shareDownload','hostOf',
  stripTypeScriptTypes(code,{mode:'transform'})+'; return {mediaRefresh,originalFile}')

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
  const {mediaRefresh}=build(Session,()=>true,()=>true)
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
      async direct(row){s.calls.push('personal');return row.download},
      downloadHeaders(url){return {Origin:new URL(url).origin}}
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
