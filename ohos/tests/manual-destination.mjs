// Synthetic accounts, listings, secure storage and writes. No browser or real drives.
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'
const source=name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const sheet=source('Destination.ets').split('  @Builder')[0].replace(/@Component\s+struct Destination/,'class Destination')
  .replaceAll('@State ','')+'\n}'
const page=source('CloudPanel.ets')
function method(name){
  const pos=page.search(new RegExp('^  private (?:async )?'+name+'\\(','m'))
  assert.ok(pos>=0,name)
  return page.slice(pos,page.indexOf('\n  }',pos)+4)
}
const panel=['destination','submitDestination','presentSheet','closeSheet','finishSheet','clearSelection','sheetError']
  .map(method).join('\n')
const code=['Files.ts','Capabilities.ts','DirectorySearchModel.ts','Restore.ts','ManualDestination.ets'].map(source).join('\n')+
  '\n'+sheet+'\nclass Panel {\n'+panel+'\n}'
const text=stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {Panel,Destination,ManualDestination}'
const flush=()=>new Promise(resolve=>setImmediate(resolve))
const file={name:'example.txt',id:'source',bytes:48,folder:false,download:''}
const folder=(id,name)=>({id,name,folder:true,download:'',bytes:0})
const A='local-owner-A', B='local-owner-B'
function setup(platform='quark') {
  const s={active:A,other:B,subject:B,map:new Map(),reads:[],writes:[],closed:[],errors:[],sources:[],folders:[],
    valid:true,bound:true,login:0,selected:0}
  s.tree=id=>({'0':[folder('root-'+id,'private-'+id)],['root-'+id]:[folder('nested-'+id,'subfolder')],
    ['nested-'+id]:[]})
  const account=id=>({
    id,async connect(){},close(){s.closed.push(id)},
    async identify(){return s.subject},
    async list(parent){
      s.reads.push([id,parent])
      await s.beforeRead?.(id,parent)
      const rows=s.tree(id)[parent]
      if(!rows)throw Error('bad parent')
      if(s.writes.some(w=>w.id===id&&w.parent===parent)&&!s.unconfirmed)return [...rows,{...file,id:'new',grant:'new'}]
      return rows
    },
    async writeName(parent,name){s.folders.push([id,parent,name])},
    async verifyDestination(){},
    async restore(req,parent){
      s.writes.push({id,parent})
      await s.onWrite?.()
      return s.unconfirmed?['mismatch']:['new']
    }
  })
  const env={
    Secrets:{async read(key){return s.map.get(key)??''},async put(key,value){
      assert.ok(value.length<=1024)
      if(s.full)throw Error('full')
      s.map.set(key,value)
    },async remove(key){s.map.delete(key)}},
    hash:{createHash(name){const h=createHash(name);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}},
    util:{TextEncoder:class {encodeInto(text){return new TextEncoder().encode(text)}}},
    AccountStore:{
      watching:()=>()=>s.valid, ownerId:()=>s.active,ownerTitle:(_p,id)=>id==='web'?'':'remark-'+id,
      ownerAvailable:(_p,id)=>id===s.active||id===s.other&&s.bound,
      copyRows:()=>s.other?[{id:s.other,title:'remark-'+s.other,selected:false,expired:false}]:[],
      bindCopy:(p,id,from)=>{assert.equal(p,platform);assert.equal(from,p);assert.equal(id,B)
        return {platform:p,ownerId:id,valid:()=>s.valid&&s.bound}},
      verifyCopy:(binding,subject)=>binding.valid()&&binding.ownerId===subject,
      select:async()=>{s.selected++;throw Error('should not change the active account')}
    },
    DriveLogin:{open:async (p,binding)=>{await s.opening?.();return account(binding?.ownerId??s.active)},
      expired:e=>e.message.includes('已过期')},
    ShareSession:class {
      constructor(link,binding){this.binding=binding}
      cancel(){}
      async prepareRestore(items){
        s.sources.push(this.binding?.ownerId??s.active)
        await s.prepare?.()
        return {platform,items,shareId:'example',code:'test',token:'private-token',parent:'',ancestors:[]}
      }
    },
    namePinyin:undefined, ListScroller:class{scrollToIndex(){} scrollEdge(){}},
    CustomDialogController:class{close(){}}, NameDialog:()=>{},DialogAlignment:{},ScrollAlign:{},Edge:{},
    touchFeedback:()=>{},setTimeout:fn=>fn()
  }
  const {Panel,Destination}=new Function(...Object.keys(env),text)(...Object.values(env))
  s.open=async()=>{
    const p=Object.assign(new Panel(),{drive:false,session:{},link:{platform,label:'Test'},stack:[],picking:false,
      canShare:()=>true,fastShare:()=>false,history:{clear(){}},toast:x=>s.errors.push(x),
      failure:e=>s.errors.push(e.message),requestLogin:()=>s.login++,pending:false})
    await p.destination([file])
    const view=Object.assign(new Destination(),{platform,owner:p.destinationOwner,manual:p.manualDestination,selection:p.targets,
      close:()=>p.closeSheet(),onError:e=>p.sheetError(e),commit:(...args)=>p.submitDestination(...args),
      getUIContext:()=>({getPromptAction:()=>({showToast:t=>s.errors.push(t.message)})}),
      onBackReady:fn=>{view.back=fn}})
    view.aboutToAppear()
    await flush()
    return {p,view}
  }
  return s
}
async function descend(view){
  view.choose(view.rows[0])
  await flush()
  view.choose(view.rows[1])
  await flush()
}

test('a confirmed manual save restores a verified trail, no readable names, service IDs or secrets are stored',async()=>{
  const s=setup()
  const {view,p}=await s.open()
  await descend(view)
  await view.accept()
  assert.equal(p.sheetVisible,false)
  assert.deepEqual(s.writes,[{id:A,parent:'nested-'+A}])
  assert.equal(s.map.size,1)
  assert.doesNotMatch(JSON.stringify([...s.map]),/private|local-owner|subfolder|example|root-|nested-|remark|token/)
  const next=await s.open()
  assert.equal(next.view.parent(),'nested-'+A)
  assert.equal(next.view.rows.length,2)
  assert.equal(s.writes.length,1)
  assert.equal(next.view.back(),true)
  await flush()
  assert.equal(next.view.parent(),'root-'+A)
  next.view.cancel()
  assert.equal((await s.open()).view.parent(),'nested-'+A)
})

test('changing the destination never selects an account globally or borrows its source grant',async()=>{
  const s=setup()
  const {p,view}=await s.open()
  const old=view.rows[0]
  await view.switchOwner(1)
  await flush()
  view.choose(old)
  await flush()
  assert.equal(view.parent(),'0')
  await descend(view)
  await view.createFolder('example')
  await flush()
  assert.deepEqual(s.folders,[[B,'nested-'+B,'example']])
  await view.accept()
  assert.deepEqual(s.sources,[B])
  assert.deepEqual(s.writes,[{id:B,parent:'nested-'+B}])
  assert.equal(s.selected,0)
  assert.equal(p.sheetVisible,false)
  const next=await s.open()
  assert.equal(next.view.parent(),'0')
  await next.view.switchOwner(1)
  await flush()
  assert.equal(next.view.parent(),'nested-'+B)
  await next.view.switchOwner(0)
  await flush()
  assert.equal(next.view.parent(),'0')
  assert.equal(s.active,A)
})

test('missing, renamed, read-only, duplicated and reissued folders fall back without a write',async()=>{
  for(const reason of ['missing','name','lock','duplicate','grant','space','malformed']){
    const s=setup('baidu')
    const original=s.tree
    s.tree=id=>{
      const tree=original(id)
      tree['0'][0].grant='9876'
      return tree
    }
    const {view}=await s.open()
    await descend(view)
    await view.accept()
    assert.equal(s.map.size,1)
    if(reason==='malformed')s.map.set([...s.map.keys()][0],'bogus')
    s.tree=id=>{
      const tree=original(id)
      const f=tree['0'][0]
      f.grant='9876'
      if(reason==='missing')tree['root-'+id]=[]
      if(reason==='name')f.name='different'
      if(reason==='lock')f.readOnly=true
      if(reason==='duplicate')tree['0'].push({...f})
      if(reason==='grant')f.grant='1234'
      if(reason==='space')f.spaceId='another'
      return tree
    }
    const next=await s.open()
    assert.equal(next.view.parent(),'0',reason)
    assert.equal(s.writes.length,1)
  }
})

test('revoked, replaced, expired and cancelled alternate accounts never write or sign the default account out',async()=>{
  for(const reason of ['switch','open','mismatch','expired','before','during','inactive']) {
    const s=setup()
    const {view,p}=await s.open()
    if(reason==='switch')s.opening=()=>{s.valid=false}
    if(reason==='open')s.opening=()=>{view.cancel()}
    if(reason==='mismatch')s.subject=A
    if(reason==='expired')s.beforeRead=id=>{if(id===B)throw Error('登录已过期')}
    await view.switchOwner(1)
    await flush()
    if(reason==='before')s.subject=A
    if(reason==='during')s.prepare=()=>{s.bound=false}
    if(reason==='inactive')s.bound=false
    await view.accept()
    assert.equal(s.writes.length,0,reason)
    assert.equal(s.login,0,reason)
    assert.equal(s.selected,0)
    assert.equal(s.map.size,0)
    p.closeSheet()
  }
})

test('folder creation and uncertain writes never change preferences, failed preference storage cannot replay a completed write',async()=>{
  for(const reason of ['create','uncertain','full','legacy','after']) {
    const s=setup()
    if(reason==='legacy')s.active=''
    const {view,p}=await s.open()
    await descend(view)
    s.unconfirmed=reason==='uncertain'
    s.full=reason==='full'
    if(reason==='after')s.onWrite=()=>{s.valid=false}
    if(reason==='create')await view.createFolder('new-folder')
    else {await view.accept(); await view.accept()}
    assert.equal(s.map.size,0,reason)
    assert.equal(s.writes.length,reason==='create'?0:1,reason)
    if(reason==='full')assert.ok(s.errors.some(msg=>msg.includes('已转存')))
    p.closeSheet()
  }
})

test('the full 64-level trail fits in one asset, final proof is mandatory and intentionally choosing root forgets it',async()=>{
  const s=setup()
  const path=Array.from({length:64},(_,i)=>folder('nested-'+i,'private-name-'+i))
  const tree={'0':[path[0]]}
  path.forEach((dir,i)=>{tree[dir.id]=i+1<path.length?[path[i+1]]:[]})
  s.tree=()=>tree
  const {p}=await s.open()
  const manual=p.manualDestination
  await manual.remember(manual.owner,path)
  const [key,saved]=[...s.map][0]
  assert.ok(saved.length<=1024)
  const hydrated=await manual.recall(manual.owner,tree['0'],()=>true)
  assert.equal(hydrated.path.length,64)
  assert.deepEqual(hydrated.path,path)
  s.map.set(key,saved.slice(0,-1)+(saved.endsWith('f')?'0':'f'))
  const mismatch=await manual.recall(manual.owner,tree['0'],()=>true)
  assert.deepEqual(mismatch.path,[])
  assert.equal(mismatch.unavailable,true)
  s.map.set(key,saved)
  const next=await s.open()
  assert.equal(next.view.parent(),'nested-63')
  await next.view.open([])
  await next.view.accept()
  assert.equal(s.map.size,0)
  assert.deepEqual(s.writes,[{id:A,parent:'0'}])
})

test('a pending manual write stays on the confirmed account across repeated taps and back',async()=>{
  const s=setup()
  const {view}=await s.open()
  await view.switchOwner(1)
  const ready=Promise.withResolvers(), finish=Promise.withResolvers()
  s.onWrite=async()=>{ready.resolve();await finish.promise}
  const saved=view.accept()
  await ready.promise
  assert.equal(view.back(),true)
  await view.switchOwner(0)
  await view.accept()
  finish.resolve()
  await saved
  assert.deepEqual(s.writes,[{id:B,parent:'0'}])
  assert.equal(s.selected,0)
})

test('a cancelled large-directory recall yields before requesting any matching child',async()=>{
  const s=setup()
  const {p}=await s.open()
  const manual=p.manualDestination
  const tree=s.tree(A)
  await manual.remember(manual.owner,tree['0'])
  let active=true
  const rows=Array.from({length:300},(_,i)=>folder('other-'+i,'folder-'+i)).concat(tree['0'])
  const initial=s.reads.length
  const pending=manual.recall(manual.owner,rows,()=>active)
  await Promise.resolve()
  active=false
  await pending.catch(()=>{})
  assert.equal(s.reads.length,initial)
})
