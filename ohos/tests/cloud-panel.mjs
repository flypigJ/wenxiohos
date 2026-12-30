import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const code = readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets', import.meta.url), 'utf8')
const method = name => {
  const head = code.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(head >= 0, name)
  return code.slice(head, code.indexOf('\n  }', head) + 4)
}

test('multi-select download follows the selected rows, independent of unselected links', () => {
  const list = readFileSync(new URL('../entry/src/main/ets/cloud/DirectoryList.ets', import.meta.url), 'utf8')
  const direct = list.match(/^  private direct\(file: DriveFile\)[\s\S]*?\n  }/m)[0]
  const src = 'class P {\n' + method('selected') + '\n' + method('selectedDownloadable') +
    '\n}\nclass List {\n' + direct + '\n}'
  const {P,List} = new Function('fileKey', stripTypeScriptTypes(src,{mode:'transform'}) +
    '\nreturn {P,List}')(f=>f.id)
  const rows = [
    { id:'none', folder:false, download:'' }, { id:'linked', download:'https://example.invalid/item' },
    { id:'denied', downloadBlocked:true, download:'https://example.invalid/no' },
    { id:'space', folder:true, space:true }, { id:'folder', folder:true }
  ]
  for (const platform of ['github','quark']) {
    for (const supported of [false,true]) {
      const view = Object.assign(new P(), { items:rows, visible:rows, link:{platform}, downloadable:()=>supported })
      const rowMenu = Object.assign(new List(), { downloadable:supported, platform })
      for (const chosen of [[], ...rows.map(f=>[f.id]), ['none','denied'], ['none','linked']]) {
        view.chosen = chosen
        assert.equal(view.selectedDownloadable(), rows.some(f=>chosen.includes(f.id) && rowMenu.direct(f)))
      }
    }
  }
})
function panel() {
  const names = ['showWeb','mutate','expired','loadDrive','loginContext','parent','closeSheet','clearSelection','clearFavorites','continueExpiry','restorePath']
  const owner = { close() {}, async list() { throw new Error('expired') } }
  const events = []
  const store = {
    ownerId: () => 'fixture-owner',
    expire: async () => events.push('expire'),
    prepareLogin: async () => events.push('login')
  }
  const source = 'class Panel {\n' + names.map(method).join('\n') + '\n}'
  const Panel = new Function('AccountStore','DriveLogin','touchFeedback','Presence','webview',
    stripTypeScriptTypes(source, {mode:'transform'})+'; return Panel')(store,
      {expired: e => e.message === 'expired'},()=>{},{Check:'check'}, { WebviewController:class{} })
  const model = Object.assign(new Panel(),{
    link:{platform:'quark'}, owner, account:owner, drive:true, info:'ready', pending:false, web:false,
    driveRead:0, webRevision:0, busy:false, disposed:false, stack:[{id:'here'}], items:[{id:'old'}], error:'',
    history:{clear(){}}, stopSearch(){}, onPresence(){}, capacity(){}, toast(){}, failure(e){ throw e }
  })
  return { model, events, store, owner }
}

test('a login expiry on the post-mutation listing cannot strand a signed-out drive',async () => {
  const {model, events} = panel()
  await model.mutate(async ()=>events.push('write'),'done')
  assert.deepEqual(events,['write','expire','login'])
  assert.equal(model.web,true)
  assert.equal(model.pending,false)
  assert.equal(model.account,undefined)
  assert.equal(model.drive,false)
  assert.deepEqual(model.resumeStack,[{id:'here'}])
})

test('failure to prepare the isolated browser leaves a retryable login surface',async () => {
  const {model, store} = panel()
  store.prepareLogin = async () => { throw new Error('locked') }
  await model.loadDrive([])
  assert.equal(model.web,false)
  assert.equal(model.drive,false)
  assert.equal(model.account,undefined)
  assert.equal(model.busy,false)
  assert.match(model.error,/登录/)
})

test('a background expiry waits for the active operation and resumes login exactly once', async () => {
  const {model, events, owner} = panel()
  model.pending = true
  await model.loadDrive([],true)
  assert.equal(model.account,owner)
  assert.deepEqual(events,[])
  model.pending = false
  model.continueExpiry()
  model.continueExpiry()
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(events,['expire','login'])
  assert.equal(model.web,true)
})

test('re-login rebuilds a family path from fresh roots and refuses missing or reclassified spaces', async () => {
  for(const mode of ['live','removed','changed']) {
    const {model, owner} = panel()
    model.stack=[]
    model.items=[{id:'personal'}]
    const space={id:'@tianyi:1',space:true,name:'家庭',readOnly:true,spaceId:'@tianyi:1',folder:true}
    const folder={id:'@tianyi:1:f',name:'周末',readOnly:true,spaceId:'@tianyi:1',folder:true}
    const requests=[]
    owner.list = async key => {
      requests.push(key)
      if (key==='@spaces') return mode==='removed'?[]:[{...space,token:'new'}]
      if (key===space.id) return [{...folder,readOnly:mode!=='changed',token:'new'}]
      if (key===folder.id) return [{id:'photo'}]
      throw new Error('unexpected path')
    }
    await model.restorePath(owner,[space,folder])
    if (mode==='live') {
      assert.deepEqual(requests,['@spaces',space.id,folder.id])
      assert.ok(model.stack.every(entry=>entry.token==='new'))
      assert.deepEqual(model.items,[{id:'photo'}])
    } else {
      assert.deepEqual(model.stack,[])
      assert.deepEqual(model.items,[{id:'personal'}])
      assert.ok(!requests.includes(folder.id))
    }
  }
})

function sharedPanel() {
  const events=[]
  const state={expired:false,generation:0}
  const store={
    watching(){const value=state.generation;return ()=>value===state.generation},
    expired(){return state.expired},
    async expire(){events.push('expire');state.generation++;state.expired=true;state.onExpiry?.()}
  }
  const body=['renewShareLogin','requestLogin','resumeShare','endLogin'].map(method).join('\n')
  const Model=new Function('AccountStore','Presence',stripTypeScriptTypes('class P{\n'+body+'\n}',{mode:'transform'})+
    ';return P')(store,{Check:'check'})
  const file={id:'123',name:'x.pdf',bytes:120,grant:'old',folder:false,modified:17}
  const model=Object.assign(new Model(),{
    link:{platform:'quark',url:'https://pan.quark.cn/s/example'},session:{},stack:[{id:'dir'}],
    items:[file],nativeDrive:()=>true,fastShare:()=>false,history:{clear(){events.push('clear')}},
    getUIContext:()=>({showAlertDialog(){events.push('ask')}}),
    beginLogin:async roots=>{events.push('login');model.web=true;model.pendingDownload=roots},
    stopLogin(){},onPresence:(_id,status)=>events.push(status),
    async load(path,signed){
      assert.equal(signed,true);assert.deepEqual(path,model.stack)
      events.push('refresh')
      model.session={}
      await Promise.resolve()
      model.items=state.rows??[{...file,grant:'fresh'}]
      state.onList?.()
    },
    async preview(item){events.push('preview:'+item.grant)},
    async downloadBatch(items){events.push('download:'+items[0].grant)},
    async destination(items){events.push('save:'+items[0].grant)},
    toast(){events.push('notice')}
  })
  return {model,state,events,file}
}

test('an expired share revokes only the current account before login, guest refusals still ask',async()=>{
  const {model,state,events,file}=sharedPanel()
  model.requestLogin([file],undefined,false)
  assert.deepEqual(events,['ask'])
  await model.renewShareLogin([file],undefined,[])
  assert.equal(state.expired,true)
  assert.deepEqual(events,['ask','clear','check','expire','login'])
  assert.equal(model.pendingDownload[0],file)
  const stale=sharedPanel()
  stale.state.onExpiry=()=>{stale.state.expired=false;stale.state.generation++}
  await stale.model.renewShareLogin([stale.file],undefined,[])
  assert.equal(stale.model.web,undefined)
  assert.deepEqual(stale.events,['clear','check','expire'])
})

test('after sign-in, only a matching row from a new session resumes the chosen action',async()=>{
  for(const action of ['download','preview','save','denied','changed','duplicate','switched','left']){
    const {model,state,file,events}=sharedPanel()
    if(action==='denied')state.rows=[{...file,downloadBlocked:true}]
    if(action==='changed')state.rows=[{...file,modified:18}]
    if(action==='duplicate')state.rows=[file,file]
    if(action==='switched')state.onList=()=>state.generation++
    if(action==='left')state.onList=()=>model.session={}
    await model.resumeShare(action==='save'?[]:[file],action==='preview'?file:undefined,action==='save'?[file]:[])
    assert.deepEqual(events,['switched','left'].includes(action)?['refresh']:
      ['denied','changed','duplicate'].includes(action)?['refresh','notice']:['refresh',action+':fresh'])
  }
})
