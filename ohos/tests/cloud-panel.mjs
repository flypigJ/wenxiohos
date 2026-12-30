import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { driveFixture, loadDrive } from './support/drive.mjs'
import { woHash } from './support/wopan-hash.mjs'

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
  for (const platform of ['aliyun','quark']) {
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
function panel(kind=()=> 'file') {
  const names = ['showWeb','beginAccounts','changeAccount','finishAccounts','chooseAccount','mutate','expired','loadDrive','loginContext','parent','presentSheet','closeSheet','checkedWrite<T>','finishSheet','clearSelection','clearFavorites','continueExpiry','restorePath',
    'load','nextPage','previous','stopSearch','finishVisit','returnToSearch','setDirection','folderFrame','refreshFolder','folderAction','liveFile','reloadHit','canShare','canManageHit','openHit','searchBatch',
    'action','copyNames','selected','selectedWritable','selectable','selectionRows','selectAll','favoriteLocation','hitFavorite','showFavorites','updateFavorite','showFavoriteRows',
    'destination','beginSelection','submitDestination','chooseSpace','switchWorkspace','spaceId','readOnly','remove','movable','webEdit','stopEdit']
  const owner = { close() {}, async list() { throw new Error('expired') } }
  const events = []
  const store = {
    watching: () => () => true,
    ownerId: () => 'fixture-owner',
    expire: async () => events.push('expire'),
    prepareLogin: async () => events.push('login')
  }
  const read = file => readFileSync(new URL('../entry/src/main/ets/cloud/'+file,import.meta.url),'utf8')
  const trail = read('DirectoryTrail.ets').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const direction = read('Files.ts').match(/function changeDirection\([^]*?\n\}/)[0]
  const key = read('Files.ts').match(/function fileKey\([^]*?\n\}/)[0]
  const searchModel=read('DirectorySearchModel.ts').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const restore=read('Restore.ts').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const shares=read('ShareCapabilities.ts').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const browseOnly=read('FileControls.ets').match(/function browseOnlyEntry\([^]*?\n\}/)[0]
  const source = [trail,direction,key,searchModel,restore,shares,browseOnly,'class Panel {',...names.map(method),'}'].join('\n')
  const {Panel, DirectoryTrail} = new Function('AccountStore','DriveLogin','touchFeedback','Presence','webview','$r','kind',
    stripTypeScriptTypes(source, {mode:'transform'})+'; return {Panel,DirectoryTrail}')(store,
    {expired: e => e.message === 'expired'},()=>{},{Check:'check',Off:'off'}, { WebviewController:class{} },key=>key,kind)
  const model = Object.assign(new Panel(),{
    link:{platform:'quark'}, owner, account:owner, drive:true, info:'ready', pending:false, web:false,
    driveRead:0, webRevision:0, busy:false, disposed:false, stack:[{id:'here'}], items:[{id:'old'}], error:'',
    history:new DirectoryTrail(), pages:new WeakMap(), folderStamp:1, refreshingStamp:-1, folderDirection:0, scrollOffset:0,
    getUIContext:()=>({animateTo:(_options,fn)=>fn()}), action:(name,[row])=>events.push([name,row]),
    stopSearch(){}, onPresence(){}, capacity(){}, bindFavorites(){}, toast(){}, failure(e){ throw e }
  })
  return { model, events, store, owner }
}

test('cancelling a move returns to exactly the selection mode where it started', async () => {
  for (const picking of [false, true]) {
    for (const close of ['button', 'back']) {
      const { model, owner } = panel()
      const targets = picking ? [{id:'a'}, {id:'b'}] : [{id:'a'}]
      model.picking = picking
      model.chosen = picking ? ['f:b', 'f:a'] : []
      const original = model.chosen.slice()
      await model.destination(targets)
      assert.equal(model.destinationOwner, owner)
      assert.deepEqual(model.targets, targets)
      if (close === 'button') model.closeSheet()
      else assert.equal(model.previous(false), true)
      assert.equal(model.sheetVisible,false)
      assert.equal(model.mode,'目标')
      assert.equal(model.destinationValid,undefined)
      model.finishSheet()
      assert.equal(model.mode, '')
      assert.deepEqual(model.targets,[])
      assert.equal(model.picking, picking)
      assert.deepEqual(model.chosen, original)
    }
  }
})

test('Lanzou allows a multiple-file move but not a mixed selection and retires a partial move before refresh',async()=>{
  const {model,owner,events}=panel()
  model.link.platform='lanzou'
  model.listingCurrent=()=>true
  model.items=[{id:'f:123',folder:false},{id:'f:124',folder:false}]
  assert.equal(model.movable(model.items),true)
  assert.equal(model.movable([...model.items,{id:'d:123',folder:true}]),false)
  const target={id:'d:124',folder:true}
  model.toast=text=>events.push(text)
  owner.move=async(_items,parent,_grant,edit)=>{
    assert.equal(parent,target.id)
    assert.deepEqual(edit.source,model.stack)
    assert.deepEqual(edit.destination,[target])
    assert.equal(model.sheetVisible,true)
    assert.equal(model.mode,'移动文件')
    assert.equal(model.editingWeb,edit)
    edit.progress(1,2)
    assert.deepEqual([model.editDone,model.editCount],[1,2])
    edit.submitted=2
    edit.confirmed=1
    throw Error('result unknown')
  }
  model.loadDrive=async()=>events.push('refresh')
  model.beginSelection(model.items)
  await model.destination(model.items)
  await model.submitDestination(target.id,target,[target])
  assert.equal(model.sheetVisible,false)
  assert.equal(model.editingWeb,undefined)
  assert.equal(model.pending,false)
  assert.equal(model.picking,false)
  assert.deepEqual(model.chosen,[])
  assert.match(events[0],/已提交 2 项.*已确认 1 项/)
  await model.submitDestination(target.id,target,[target])
  assert.deepEqual(events.slice(1),['refresh'])
})

test('CTFile move carries both paths and retires one uncertain batch before refreshing the source',async()=>{
  const {model,owner,events}=panel()
  model.link.platform='ctfile'
  model.listingCurrent=()=>true
  owner.uploadSpace=()=> '45'
  model.stack=[{id:'d1',folder:true,spaceId:'45'}]
  model.items=[{id:'f7',folder:false,spaceId:'45'}]
  const target={id:'@ctfile:46',folder:true,spaceId:'46',space:true}
  model.toast=text=>events.push(text)
  owner.move=async(items,parent,_grant,edit)=>{
    assert.deepEqual(items,model.items)
    assert.equal(parent,'0')
    assert.deepEqual(edit.source,model.stack)
    assert.deepEqual(edit.destination,[target])
    assert.equal(model.sheetVisible,true)
    assert.equal(model.mode,'移动文件')
    assert.equal(edit.current(),true)
    assert.equal(model.editingWeb,edit)
    assert.equal(model.editCount,0)
    edit.submitted=1
    throw Error('result unknown')
  }
  model.loadDrive=async path=>{assert.deepEqual(path,model.stack);events.push('refresh')}
  await model.destination(model.items)
  await model.submitDestination('0',target,[target])
  await model.submitDestination('0',target,[target])
  assert.equal(model.editingWeb,undefined)
  assert.match(events[0],/已提交 1 项.*已确认 0 项/)
  assert.deepEqual(events.slice(1),['refresh'])
})

test('stopping a move waits for the current receipt, refuses another submit and reports only confirmed changes',async()=>{
  const {model,owner,events}=panel()
  model.link.platform='lanzou'
  model.listingCurrent=()=>true
  model.items=[{id:'f:123',folder:false},{id:'f:124',folder:false}]
  model.toast=message=>events.push(message)
  model.loadDrive=async()=>events.push('refresh')
  const target={id:'d:9',folder:true}
  let resume
  const receipt=new Promise(resolve=>{resume=resolve})
  owner.move=async(_items,_parent,_grant,edit)=>{
    events.push('submit')
    edit.submitted=1
    edit.progress(0,2)
    await receipt
    edit.confirmed=1
    edit.progress(1,2)
    if(edit.cancelled)throw Error('已停止操作')
    events.push('second submit')
  }
  await model.destination(model.items)
  const move=model.submitDestination(target.id,target,[target])
  assert.equal(model.previous(false),true)
  assert.equal(model.editingWeb.cancelled,undefined)
  model.stopEdit()
  model.stopEdit()
  assert.equal(model.sheetVisible,true)
  assert.equal(model.editStopping,true)
  assert.equal(model.pending,true)
  await model.submitDestination(target.id,target,[target])
  assert.deepEqual(events,['submit'])
  resume()
  await move
  assert.equal(model.sheetVisible,false)
  assert.equal(model.pending,false)
  assert.deepEqual(events,['submit','已提交 1 项，已确认 1 项，其余已停止','refresh'])
})

test('Lanzou confirms all descendants before deletion and ignores a stale account callback',async()=>{
  for(const stale of [true,false]){
    const {model,owner,events}=panel()
    model.link.platform='lanzou'
    let valid=true,dialog
    model.listingCurrent=()=>valid
    model.getUIContext=()=>({showAlertDialog:options=>{dialog=options}})
    model.toast=text=>events.push(text)
    model.items=[{id:'d:123',folder:true,name:'folder'}]
    owner.remove=async(_items,edit)=>{
      assert.equal(model.sheetVisible,true)
      assert.equal(model.mode,'删除文件')
      events.push('submit');edit.submitted=3;edit.confirmed=3;edit.consumed=true
    }
    model.loadDrive=async()=>events.push('refresh')
    model.remove(model.items)
    assert.match(dialog.message,/文件夹.*全部/)
    assert.equal(events.length,0)
    valid=!stale
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    if(stale)assert.ok(!events.includes('submit'))
    else assert.deepEqual(events,['submit','已删除 3 项','refresh'])
  }
})

test('a pending move consumes back and cannot replay after an uncertain reply', async () => {
  const {model, owner, events} = panel()
  const result = Promise.withResolvers()
  model.failure = error => events.push(error.message)
  owner.move = (_items, parent) => { events.push(parent); return result.promise }
  model.listingCurrent = () => true
  model.items = [{id:'a'}]
  await model.destination(model.items)
  const moving = model.submitDestination('there')
  assert.equal(model.previous(false), true)
  assert.equal(model.destinationOwner, owner)
  await model.submitDestination('duplicate')
  result.reject(Error('lost reply'))
  await moving
  assert.equal(model.sheetVisible,false)
  await model.submitDestination('stale tap')
  assert.deepEqual(events, ['there', 'lost reply'])
})

test('back during a slow pull never exposes files from the child in an uncached parent',async()=>{
  const {model,owner,events}=panel()
  const calls=[]
  owner.list=id=>new Promise(resolve=>calls.push({id,resolve}))
  const child=model.folderFrame()
  const row=model.items[0]
  const pull=model.refreshFolder(child.stamp)
  assert.equal(model.items[0],row)
  model.folderAction(child.stamp,'删除',row)
  assert.equal(model.previous(false),true)
  const root=model.folderFrame()
  assert.deepEqual(calls.map(call=>call.id),['here','0'])
  assert.equal(root.depth,0)
  assert.notEqual(model.refreshingStamp,root.stamp)
  assert.deepEqual(model.items,[])
  model.folderAction(root.stamp,'删除',row)
  assert.deepEqual(events,[])
  calls[0].resolve([row])
  await pull
  assert.equal(model.busy,true)
  assert.deepEqual(model.items,[])
  calls[1].resolve([{id:'root'}])
  await new Promise(resolve=>setImmediate(resolve))
  assert.deepEqual(model.items,[{id:'root'}])
  assert.equal(model.busy,false)
})

test('cached back and sibling navigation isolate delayed pull events, actions and refresh completion',async()=>{
  const {model,owner,events}=panel()
  const calls=[]
  owner.list=id=>new Promise(resolve=>calls.push({id,resolve}))
  const sibling={id:'sibling',folder:true}
  const row={id:'same',name:'same.txt',bytes:1,modified:1,contentRevision:'v1',spaceId:'space'}
  model.history.remember([],[sibling,row],24,undefined,()=>true)
  const old=model.folderFrame()
  const first=model.refreshFolder(old.stamp)
  model.previous(false)
  assert.equal(model.items[1],row)
  assert.equal(model.busy,false)
  await model.refreshFolder(old.stamp)
  const loading=model.load([sibling])
  assert.deepEqual(model.items,[])
  assert.deepEqual(calls.map(call=>call.id),['here','sibling'])
  calls[1].resolve([row])
  await loading
  const current=model.folderFrame()
  model.folderAction(old.stamp,'删除',row)
  const second=model.refreshFolder(current.stamp)
  await model.refreshFolder(current.stamp)
  calls[0].resolve([{id:'late'}])
  await first
  assert.equal(model.refreshingStamp,current.stamp)
  assert.equal(model.busy,true)
  assert.deepEqual(model.items,[row])
  assert.deepEqual(calls.map(call=>call.id),['here','sibling','sibling'])
  const fresh={...row,contentRevision:'v2',grant:'new'}
  calls[2].resolve([fresh])
  await second
  assert.equal(model.refreshingStamp,-1)
  assert.equal(model.busy,false)
  for (const stale of [row,{...fresh,modified:2},{...fresh,spaceId:'other'}]) {
    model.folderAction(current.stamp,'删除',stale)
  }
  assert.deepEqual(events,[])
  model.folderAction(current.stamp,'下载',{...fresh,grant:'old'})
  assert.deepEqual(events,[['下载',fresh]])
})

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
    ownerId(){return state.owner || ''},
    async expire(){events.push('expire');state.generation++;state.expired=true;state.onExpiry?.()}
  }
  const body=['renewShareLogin','requestLogin','resumeShare','endLogin'].map(method).join('\n')
  const key = readFileSync(new URL('../entry/src/main/ets/cloud/Files.ts', import.meta.url),'utf8')
    .match(/function fileKey\([^]*?\n\}/)[0]
  const Model=new Function('AccountStore','Presence',stripTypeScriptTypes(key+'\nclass P{\n'+body+'\n}',{mode:'transform'})+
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

test('a blocked ancestor prevents both single and batch search actions before resolution', async()=>{
  const {model,events}=panel()
  model.searching=true
  const path=[{id:'d',folder:true,downloadBlocked:true}]
  const row={id:'selected',name:'selected',folder:false}
  model.toast=t=>events.push(t)
  for(const action of ['下载','复制到']) {
    await model.openHit(action,path,row)
    model.searchBatch(action,[{path,files:[row]}])
  }
  assert.equal(events.length,4)
  assert.ok(events.every(t=>typeof t==='string'&&t.includes('不支持')))
})

test('a parent replaced after search never authorizes an old row or moves the browser',async()=>{
  const {model,owner,events}=panel()
  const path=[{id:'folder',name:'before',folder:true}]
  const hit={id:'f',folder:false,name:'name',bytes:1}
  const reads=[]
  owner.list=async id=>{reads.push(id);return id==='0'?[{...path[0],name:'after'}]:[hit]}
  model.searching=true
  model.failure=e=>events.push(e.message)
  await model.openHit('下载',path,hit)
  assert.deepEqual(reads,['0'])
  assert.deepEqual(events,['搜索结果已变化，请重新搜索'])
  assert.equal(model.stack[0].id,'here')
  assert.equal(model.busy,false)
})

test('a reused Baidu path or changed original cannot redirect a search or an old menu to a replacement', async () => {
  const hit = {name:'same.mp4', id:'/sub/same.mp4', folder:false, bytes:4096, modified:15, grant:'111'}
  const {model,events} = panel()
  model.link.platform = 'baidu'
  model.searching = true
  model.reveal = () => {}
  model.reloadHit = async path => { model.stack = path; model.items = [{...hit,grant:'222'}]; return true }
  await model.openHit('下载', [{id:'/'},{id:'/sub'}], hit)
  model.folderAction(model.folderStamp,'删除',hit)
  assert.deepEqual(events, [])
  const current = model.items[0]
  for (const old of [{...current,md5:'2'},{...current,contentRevision:'old'},{...current,grant:undefined}]) {
    model.folderAction(model.folderStamp,'删除',old)
  }
  assert.deepEqual(events, [])
  model.folderAction(model.folderStamp,'下载',{...current})
  assert.deepEqual(events,[['下载',current]])
  model.drive = false
  const folder = {...hit, folder:true}
  model.items = [{...folder, grant:'222'}]
  assert.equal(model.liveFile(folder),undefined)
  const file = {...hit,id:'111',grant:undefined}
  model.items = [{...file}]
  assert.equal(model.liveFile(file), model.items[0])
  model.items.push({...file})
  assert.equal(model.liveFile(file), undefined)
})

test('a live path-only Baidu share folder opens, shows details and copies its name without a reusable identity', () => {
  const {model, events} = panel()
  const folder = {id:'/视频', name:'视频', folder:true, bytes:0}
  Object.assign(model, {
    link:{platform:'baidu'}, drive:false, account:undefined, session:{}, listingCurrent:()=>true, stack:[],
    items:[folder], visible:[folder], load:path=>events.push(path), onCopy:value=>events.push(value)
  })
  delete model.action
  const invoke = name => model.folderAction(model.folderStamp, name, folder)
  assert.equal(model.liveFile(folder), undefined)
  invoke('打开')
  invoke('复制名称')
  invoke('详情')
  assert.deepEqual(events, [[folder], '视频'])
  assert.equal(model.mode, '详情')
  assert.equal(model.target, folder)
  assert.ok(model.sheetVisible)
  assert.ok(model.previous(false))
  assert.equal(model.sheetVisible, false)
})

test('path-only share rows cannot be reused after refresh, selected in bulk or used to dispatch a transfer', () => {
  const {model, events} = panel()
  const folder = {id:'/视频', name:'视频', folder:true, bytes:0}
  const state = {link:{platform:'baidu'}, drive:false, account:undefined, session:{}, listingCurrent:()=>true,
    stack:[], items:[folder], visible:[folder], picking:false, searching:false, chosen:[], downloadable:()=>true}
  const stamp = model.folderStamp
  Object.assign(model, state)
  for (const name of ['多选','下载','下载到…','转存','复制到','收藏','分享','重命名','删除','原网页']) {
    model.folderAction(stamp, name, folder)
  }
  model.folderAction(stamp - 1, '打开', folder)
  model.folderAction(stamp, '打开', {...folder})
  for (const patch of [{items:[{...folder}]}, {items:[folder,{...folder}]}, {visible:[]}, {picking:true},
    {searching:true}, {listingCurrent:()=>false}, {listingCurrent:undefined}, {session:undefined},
    {drive:true}, {account:{}}]) {
    Object.assign(model, state, patch)
    for (const name of ['打开','详情','复制名称']) model.folderAction(stamp, name, folder)
  }
  assert.deepEqual(events, [])
  Object.assign(model, state)
  assert.equal(model.selectable(), false)
  const child = {...folder, id:'/资料', name:'资料', grant:'42'}
  const file = {id:'64', name:'影片', folder:false, bytes:10}
  model.items = model.visible = [folder, child, file]
  assert.equal(model.selectable(), true)
  model.selectAll()
  assert.deepEqual(model.chosen, ['d:/资料','f:64'])
  model.selectAll()
  assert.deepEqual(model.chosen, [])
  model.folderAction(stamp,'下载',child)
  assert.deepEqual(events, [['下载',child]])
})

test('resuming a share after login rejects a different Baidu folder or original digest and preserves file kind', async () => {
  for (const change of ['id','digest','duplicate','same-id-folder']) {
    const {model,state,file,events} = sharedPanel()
    if (change === 'id') {
      model.link.platform = 'baidu'
      Object.assign(file, {id:'/a',folder:true,name:'a',bytes:0,grant:'21'})
      state.rows = [{...file,grant:'22'}]
    }
    if (change === 'digest') {
      file.md5 = 'a'.repeat(32)
      state.rows = [{...file,md5:'b'.repeat(32)}]
    }
    if (change === 'duplicate') state.rows = [file,{...file},{...file}]
    if (change === 'same-id-folder') state.rows = [{...file,folder:true},{...file,grant:'fresh'}]
    await model.resumeShare([file],undefined,[])
    assert.deepEqual(events,['refresh',change === 'same-id-folder' ? 'download:fresh':'notice'])
  }
})

test('CTFile switches at the true root and never replaces the previous page with stale space replies',async()=>{
  for (const mode of ['ok','readonly','changed','mixed','closed']) {
    const {model,owner}=panel()
    model.link.platform='ctfile'
    model.terms=new Map()
    model.listingCurrent=()=>!model.stale
    model.accountInfo=()=> 'space'
    model.failure=()=>{}
    const events=[]
    const next={
      async connect(quota,workspace){assert.equal(quota,false);assert.equal(workspace,'29')},
      readWorkspace(){return mode==='changed'?'30':'29'},
      uploadSpace(){return mode==='readonly'?'':'29'},
      async list(id){assert.equal(id,'0');if(mode==='closed')model.stale=true
        return [{id:'d3',spaceId:mode==='mixed'?'30':'29'}]},
      close(){events.push('next')}
    }
    owner.forkReader=()=>next
    owner.close=()=>events.push('old')
    const opened=await model.switchWorkspace('29')
    const ok=mode==='ok'||mode==='readonly'
    assert.equal(opened,ok)
    assert.equal(model.account,ok?next:owner)
    assert.deepEqual(model.stack,ok?[]:[{id:'here'}])
    assert.equal(model.items[0].id,ok?'d3':'old')
    assert.deepEqual(events,[ok?'old':'next'])
    if(ok) {
      assert.equal(model.spaceId(),'@ctfile:29')
      assert.equal(model.readOnly(),mode==='readonly')
    }
  }
})

test('grouped search login resumes from the root even if the previously viewed sibling vanished',async()=>{
  const {model,file,events}=sharedPanel()
  const group={path:[{id:'other',folder:true}],files:[file]}
  model.load=async (path,login)=>{assert.deepEqual(path,[]);assert.equal(login,true);model.session={}}
  model.downloadBatch=async (files,after,groups)=>{assert.equal(after,true);assert.deepEqual(groups,[group]);events.push('resume')}
  await model.resumeShare([file],undefined,[],[group])
  assert.deepEqual(events,['clear','resume'])
})

test('space selection loads the requested root during dismissal, never a second stale selection', async () => {
  for (const id of ['0','another']) {
    const {model}=panel()
    const calls=[]
    const root={id,space:true,folder:true,name:'target'}
    model.terms = new Map([['previous','query']])
    model.loadDrive = async path => { calls.push(path) }
    model.presentSheet('空间')
    await model.load([])
    assert.equal(calls.length,0)
    model.chooseSpace(root)
    assert.deepEqual(calls,id==='0'?[[]]:[[root]])
    assert.equal(model.terms.size,0)
    assert.equal(model.sheetVisible,false)
    assert.equal(model.mode,'空间')
    model.chooseSpace({...root,id:'late'})
    model.finishSheet()
    model.chooseSpace({...root,id:'later'})
    assert.equal(calls.length,1)
  }
})

test('a sibling search hit of equal depth reloads the actual folder before acting',async()=>{
  const {model,events}=panel()
  const here={id:'a',folder:true,name:'A'},there={id:'b',folder:true,name:'B'}
  const row={id:'id',folder:false,name:'equal.bin',bytes:20}
  model.searching=true
  model.stack=[here]
  model.items=[{...row,grant:'wrong'}]
  model.reveal=()=>{}
  model.owner.list=async id=>id==='0'?[there]:[{...row,grant:'right'}]
  await model.openHit('下载',[there],row)
  assert.equal(events[0][1].grant,'right')
  assert.deepEqual(model.stack,[there])
})

function favoriteHit(saved=false){
  const {model,owner,events,store}=panel()
  const here={id:'a',folder:true,name:'A'},there={id:'b',folder:true,name:'B'}
  const row={id:'id',folder:false,name:'equal.bin',bytes:20}
  const current={...row,grant:'right'}
  const reads=[]
  let active=true
  store.watching=()=>()=>active
  model.listingCurrent=store.watching()
  model.stack=[here]
  model.items=[{...row,grant:'wrong'}]
  model.searching=true
  model.reveal=()=>{}
  model.favoritesReady=true
  model.savedFiles=[{id:'here',path:[here],file:row}]
  if(saved)model.savedFiles.push({id:'there',path:[there],file:row})
  model.shelf={
    valid:()=>active,sort:()=>'manual',folders:()=>[],
    find:(rows,path,file)=>rows.find(r=>r.file.id===file.id&&r.path[0]?.id===path[0]?.id),
    async save(path,file){events.push([path,file]);return model.savedFiles},
    async organize(change){events.push(change);return model.savedFiles}
  }
  owner.list=async id=>{reads.push(id);return id==='0'?[there]:[current]}
  delete model.action
  return {model,owner,events,there,row,reads,current,switchAccount(){active=false}}
}

test('personal search favorites use the actual parent and fresh row for add and remove',async()=>{
  for(const saved of [false,true]){
    const {model,events,there,row,reads,current}=favoriteHit(saved)
    const action=model.hitFavorite([there],row)
    assert.equal(action,saved?'取消收藏':'收藏')
    await model.openHit(action,[there],row)
    assert.deepEqual(reads,['0',there.id])
    if(saved)assert.deepEqual(events,[{kind:'remove',id:'there'}])
    else{
      assert.equal(model.mode,'收藏')
      assert.equal(model.target,current)
      assert.equal(events.length,0)
      await model.updateFavorite({kind:'add'},model.shelf)
      assert.deepEqual(events,[[[there],current]])
    }
  }
})

test('stale or non-personal search actions cannot save a hit or remove a different bookmark',async()=>{
  for(const change of ['switch','shelf','changed','replacement','share','readonly','space','folder','workspace']){
    const {model,owner,events,there,row,current,switchAccount}=favoriteHit(true)
    if(change==='share')model.drive=false
    if(change==='readonly')row.readOnly=true
    if(change==='space')row.space=true
    if(change==='folder')there.readOnly=true
    if(change==='workspace'){
      model.link.platform='ctfile'
      owner.uploadSpace=()=>true
      owner.readWorkspace=()=>'2'
      row.spaceId=there.spaceId='1'
    }
    if(change==='changed')current.bytes++
    if(['share','readonly','space','folder','workspace'].includes(change))assert.equal(model.hitFavorite([there],row),'')
    const list=owner.list
    owner.list=async id=>{
      if(change==='switch')switchAccount()
      if(change==='shelf')model.shelf={...model.shelf}
      if(change==='replacement')model.savedFiles[1]={...model.savedFiles[1],id:'new'}
      return list(id)
    }
    model.failure=()=>{}
    await model.openHit('取消收藏',[there],row)
    assert.deepEqual(events,[],change)
    assert.ok(!model.sheetVisible)
  }
})

test('family copy is a read-only source action pinned to its original path and login generation',()=>{
  const read=name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
  const policy=read('copy/CopyPolicy.ets').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const nameRule=read('uploads/UploadFile.ets').match(/function validName\(name: string\)[\s\S]*?\n}/)[0]
  const actions=['action','canCopy','parent','readOnly','presentSheet','searchBatch'].map(method)
  const source=[policy,nameRule,'class Panel {',...actions,'}'].join('\n')
  const Panel=new Function('AccountStore','MAX_COPY_SELECTION',stripTypeScriptTypes(source,{mode:'transform'})+
    '\nreturn Panel')({ownerId:()=> 'selected',canRelogin:()=>true},200)
  for(const platform of ['c139','wopan','tianyi']){
    const prefix='@'+platform+':123'
    const root={space:true,folder:true,name:'家庭',spaceId:prefix,id:prefix,readOnly:true,download:'',bytes:0}
    const child={...root,space:false,id:prefix+':d:1'}
    const row={...child,folder:false,id:prefix+':f:2',name:'document.pdf',bytes:101,modified:161000,
      grant:'fresh',contentRevision:'a'.repeat(64)}
    let same=true
    const s=Object.assign(new Panel(),{stack:[root,child],account:{},link:{platform},drive:true,mode:'',
      downloadable:()=>true,listingCurrent:()=>same,toast(){},stopSearch(){this.searching=false}})
    assert.equal(s.canCopy(),true)
    for(const operation of ['移动','重命名','删除','分享','转存']){
      s.action(operation,[row])
      assert.equal(s.mode,'')
    }
    for(const bad of [root,child,{...row,spaceId:'elsewhere'},{...row,downloadBlocked:true},{...row,bytes:0}]){
      s.action('复制到',[bad])
      assert.equal(s.mode,'')
    }
    const sub={...child,id:prefix+':d:4',name:'nested'}
    s.action('复制到',[sub])
    assert.equal(s.mode,'复制到')
    assert.deepEqual(s.copyPaths,[[root,child]])
    s.mode=''
    s.action('复制到',[row])
    assert.equal(s.mode,'复制到')
    assert.deepEqual(s.copyPaths,[[root,child]])
    assert.notEqual(s.copyPaths[0],s.stack)
    s.mode=''
    s.searching=true
    const other={...child,id:prefix+':d:5'}
    s.searchBatch('复制到',[{path:[root,other],files:[row]}])
    assert.equal(s.mode,'复制到')
    assert.deepEqual(s.copyPaths,[[root,other]])
    same=false
    assert.equal(s.canCopy(),false)
    s.listingCurrent=()=>true
    assert.equal(s.copyCurrent(),false)
  }
})

test('foreground events do not replay a manually selected family upload',()=>{
  const task=readFileSync(new URL('../entry/src/main/ets/cloud/uploads/UploadTask.ets',import.meta.url),'utf8')
  const start=task.match(/  start\(foregroundOnly:[\s\S]*?\n  }/)[0]
  const Task=new Function(stripTypeScriptTypes('class T {\n'+start+'\n}',{mode:'transform'})+'\nreturn T')()
  for(const manualResume of [false,true]){
    const t=Object.assign(new Task(),{source:{manualResume},stopped:'background',queued:false,
      pending:()=>true,owner:()=>true})
    t.start(true)
    assert.equal(t.queued,!manualResume)
    t.start()
    assert.ok(t.queued)
  }
})

test('a share login resumes only the intended owner, bookmark and download location choice',async()=>{
  const {model,state,file}=sharedPanel()
  const calls=[]
  model.load=async (path,after,bookmark)=>{model.session={};calls.push([path,after,bookmark])}
  model.downloadBatch=async (_items,after,groups,choose)=>{calls.push([after,groups,choose])}
  state.owner='original'
  await model.resumeShare([],undefined,[],[],{owner:'original',bookmark:'selected'})
  assert.deepEqual(calls.splice(0),[[[],true,'selected']])
  state.owner='other'
  await model.resumeShare([],undefined,[],[],{owner:'original',bookmark:'selected'})
  await model.resumeShare([file],undefined,[],[],{owner:'original',chooseFolder:true})
  assert.ok(calls.every(([path,after,bookmark])=>after===true&&!bookmark&&!path.length))
  calls.length=0
  state.owner='original'
  await model.resumeShare([file],undefined,[],[],{owner:'original',chooseFolder:true})
  assert.deepEqual(calls.at(-1),[true,[],true])
})

test('changing from inside a drive or share clears the previous listing before opening the new root',()=>{
  for(const drive of [false,true])for(const result of ['switch','same','off','add','relogin','cancel']){
    const {model,events,owner}=panel()
    owner.close=()=>events.push('closed')
    Object.assign(model,{drive,account:drive?owner:undefined,session:drive?undefined:{cancel:()=>events.push('closed')},
      terms:{clear(){},bind(){}},accountRound:0,personal:drive,chosen:['old'],savedFiles:[{}],
      onPresence:(id,status)=>events.push(status),nativeDrive:()=>true,
      onClose:()=>events.push('exit'),load:(path,signed)=>events.push(['list',path,signed]),
      enterDrive:adding=>events.push(['open',!!adding,model.reloginId]),
      beginLogin:(_roots,_preview,_save,_groups,retry)=>events.push(['login',retry.owner,retry.root])})
    model.beginAccounts()
    const round=model.accountRound
    assert.equal(model.sheetVisible,true)
    model.chooseAccount(round-1,true,'stale')
    assert.equal(model.sheetVisible,true)
    if(result==='switch'||result==='off'){
      model.changeAccount('quark',result==='switch'?'check':'off')
      assert.deepEqual(model.stack,[])
      assert.deepEqual(model.items,[])
      assert.deepEqual(model.chosen,[])
      assert.deepEqual(model.savedFiles,[])
      assert.ok(events.includes('closed'))
    }
    if(result==='off'||result==='cancel')model.closeSheet()
    else model.chooseAccount(round,result==='add'||result==='relogin',result==='relogin'?'specific':'')
    assert.equal(events.some(e=>Array.isArray(e)),false)
    model.finishSheet()
    const id=result==='relogin'?'specific':''
    if(result==='add'||result==='relogin')assert.deepEqual(events.at(-1),drive?['open',true,id]:['login',id,true])
    if(result==='switch')assert.deepEqual(events.at(-1),drive?['open',false,'']:['list',[],true])
    if(result==='off')assert.deepEqual(events.at(-1),drive?'exit':['list',[],false])
    if(result==='same'||result==='cancel'){
      assert.deepEqual(model.stack,[{id:'here'}])
      assert.deepEqual(events,[])
    }
    const n=events.length
    model.finishSheet()
    assert.equal(events.length,n)
  }
})

test('Lanzou paging preserves the first page across failure, child navigation and a late last page', async () => {
  const {model}=panel()
  const folder={id:'sub',folder:true,name:'sub'}
  const file={id:'late',name:'late'}
  const calls=[]
  let more=true,finish
  const child={firstLanzouPage:async()=>[{id:'child'}],hasMoreLanzou:()=>false,cancel(){}}
  const parent={
    fork:()=>child, cancel(){}, hasMoreLanzou:()=>more,
    async firstLanzouPage(id,valid){assert.equal(id,'root');assert.ok(valid());return [folder]},
    async nextLanzouPage(){
      calls.push('next')
      if(calls.length===1) throw Error('offline')
      await new Promise(resolve=>finish=resolve)
      more=false
      return [folder,file]
    }
  }
  Object.assign(model,{link:{platform:'lanzou'},session:{fork:()=>parent},stack:[],account:undefined,drive:false})
  const path=[{id:'root',folder:true}]
  await model.load(path)
  const stamp=model.folderStamp
  assert.equal(model.pageState,'more')
  await model.nextPage(stamp,true)
  assert.equal(model.pageState,'retry')
  assert.deepEqual(model.items,[folder])
  await model.nextPage(stamp,true)
  assert.equal(calls.length,1)
  const task=model.nextPage(stamp,false)
  await model.nextPage(stamp,false)
  assert.equal(calls.length,2)
  assert.equal(model.pageState,'loading')
  await model.load([...path,folder])
  assert.equal(model.pageState,'')
  finish()
  await task
  assert.deepEqual(model.items,[{id:'child'}])
  await model.load(path)
  assert.deepEqual(model.items,[folder,file])
  assert.equal(model.pageState,'')
  await model.nextPage(stamp,false)
  assert.equal(calls.length,2)
})

test('an account change invalidates a Lanzou continuation without exposing later rows or marking a partial list complete',async()=>{
  const {model}=panel()
  const before=[{id:'first'}]
  let current=true
  const session={hasMoreLanzou:()=>true, async nextLanzouPage(){ current=false; return [...before,{id:'second'}] }}
  Object.assign(model,{session,drive:false,items:before,pageState:'more'})
  model.pages.set(session,{rows:before,state:'more',current:()=>current})
  await model.nextPage(model.folderStamp,true)
  assert.equal(model.pageState,'refresh')
  assert.deepEqual(model.items,[{id:'first'}])
  assert.equal(model.pages.get(session).rows,before)
})

test('a save-only share search checks the whole live path and all selected entries before showing a destination', async()=>{
  const dir={id:'d',folder:true,name:'dir',downloadBlocked:true}
  const a={id:'a',name:'a.txt',bytes:2,downloadBlocked:true}, b={...a,id:'b',name:'b.txt'}
  for (const change of ['none','parent','second','removed','snapshot']) {
    const {model}=panel()
    const actions=[],calls=[]
    const child={
      async list(id){
        calls.push(id)
        return id===''?[{...dir,restoreBlocked:change==='parent'}]:change==='removed'?[a]:
          [{...a,grant:'new'}, {...b,grant:'live',restoreBlocked:change==='second'}]
      },cancel(){}
    }
    Object.assign(model,{drive:false,account:undefined,searching:true,canShare:()=>true,
      session:{fork:()=>child,cancel(){}},reveal(){},action:(verb,files)=>actions.push([verb,...files.map(f=>f.grant)]),
      failure(){},stopSearch(){this.searching=false}})
    await model.openHit('转存',[dir],a,[{...b,restoreBlocked:change==='snapshot'}])
    assert.deepEqual(calls,change==='snapshot'?[]:['','d'])
    assert.deepEqual(actions,change==='none'?[['转存','new','live']]:[])
  }
})

test('a mixed-directory save uses one destination and retains each source path after initial validation',()=>{
  const {model}=panel()
  const events=[]
  Object.assign(model,{searching:true,drive:false,session:{},canShare:()=>true,openHit:(...args)=>events.push(args),
    destination:(...args)=>events.push(args),toast:msg=>events.push(msg)})
  const a={id:'a',name:'one'},b={id:'b',name:'two'}
  const groups=[{path:[],files:[a]},{path:[{id:'d',folder:true}],files:[b]}]
  model.searchBatch('转存',groups)
  assert.deepEqual(events,[[[a,b],false,groups]])
  model.searchBatch('转存',[{path:[],files:[a,b]}])
  assert.deepEqual(events.slice(1),[['转存',[],a,[b]]])
})

test('personal search management uses the hit folder, a fresh row and the normal confirmation flow', async () => {
  for (const action of ['移动','重命名','分享','删除']) {
    const {model,there,row,current,events,reads,owner} = favoriteHit()
    model.stack[0].readOnly = true
    row.downloadBlocked = current.downloadBlocked = true
    const captured = []
    if (action === '删除') {
      model.webEdit = () => undefined
      let sent = false
      owner.remove = async items => {captured.push(items[0]);sent=true}
      model.mutate = work => work()
      let dialog
      model.getUIContext = () => ({showAlertDialog: options => {dialog=options}})
      await model.openHit(action, [there], row)
      assert.equal(sent, false)
      assert.match(dialog.title,/删除/)
      dialog.secondaryButton.action()
    } else {
      model.action = (command, items) => { assert.equal(command, action); captured.push(...items) }
      await model.openHit(action, [there], row)
    }
    assert.deepEqual(reads,['0',there.id])
    assert.deepEqual(model.stack,[there])
    assert.deepEqual(captured,[current])
    assert.equal(captured[0].grant,'right')
    assert.deepEqual(events,[])
  }
})

test('search never hands off personal management for a share, a read-only space, a stale result or a mismatched account',async()=>{
  for(const mode of ['share','space','read-only','blocked ancestor','changed','account','extra','ctfile']) {
    const {model,there,row,current,events,reads,switchAccount,owner}=favoriteHit()
    const failures=[]
    model.failure = error => failures.push(error.message)
    model.action = name => events.push(name)
    if(mode==='share') {model.drive=false; model.session={}}
    if(mode==='space') there.space=true
    if(mode==='read-only') row.readOnly=true
    if(mode==='blocked ancestor') there.readOnly=true
    if(mode==='changed') current.modified=5
    if(mode==='account') switchAccount()
    if(mode==='ctfile') {
      model.link.platform='ctfile'
      there.spaceId=row.spaceId='1'
      owner.readWorkspace=owner.uploadSpace=()=>'2'
    }
    await model.openHit('删除',[there],row,mode==='extra'?[row]:[])
    assert.deepEqual(events,[],mode)
    if(mode==='changed') assert.match(failures[0],/变化/)
    else assert.deepEqual(reads,[],mode)
  }
})

test('management uses the provider restrictions and a second parent and workspace check before opening an action',async()=>{
  const {model,there,row,owner,events} = favoriteHit()
  model.link.platform='lanzou'
  assert.equal(model.canManageHit('移动',[],there),false)
  assert.equal(model.canManageHit('重命名',[],there),true)
  model.link.platform='weiyun'
  assert.equal(model.canManageHit('分享',[there],row),false)
  model.link.platform='baidu'
  assert.equal(model.canManageHit('重命名',[there],row),false)
  model.link.platform='ctfile'
  there.spaceId=row.spaceId='1'
  let space='1'
  owner.uploadSpace=owner.readWorkspace=()=>space
  assert.equal(model.canManageHit('移动',[there],row),true)
  model.action=command=>events.push(command)
  model.reloadHit = async path => {space='2';model.stack=path;model.items=[row];return true}
  await model.openHit('移动',[there],row)
  assert.deepEqual(events,[])
})

test('the personal root in a family-capable provider remains writable, while actual household roots stay read only',()=>{
  const {model,row}=favoriteHit()
  const root={id:'0',space:true,spaceId:'0',folder:true,name:'个人空间'}
  for(const id of ['c139','tianyi','wopan']){
    model.link.platform=id
    assert.equal(model.canManageHit('移动',[root],{...row,spaceId:'0'}),true)
    assert.equal(model.canManageHit('移动',[{...root,id:'@'+id+':2',readOnly:true}],row),false)
  }
})

test('a home favorite reopens only the original personal shelf and matching space, never a late account or another share',async()=>{
  for(const change of ['ok','ctfile','expired','replaced','typing','switched','revoked','missing','moved space']){
    let current=change!=='expired'
    const trips=[], opened=[],reveal=[]
    const entry={id:'saved',path:[],file:{id:'doc',name:'report.pdf',bytes:9,spaceId:'2'}}
    const methods=['bindFavorites','clearFavorites','showFavoriteRows','locateFavorite','favoriteOpened'].map(method)
    const shelf={valid:()=>true,folders:()=>[],sort:()=>'name',async list(){
      if(change==='replaced') view.driveRead++
      if(change==='typing')view.searching=true
      if(change==='switched')current=false
      return change==='missing'?[]:[entry]
    },async opened(id){opened.push(id);return [entry]},async open(item,read,valid){
      assert.equal(item,entry)
      assert.equal(valid(),true)
      const files=await read('0',[])
      if(change==='revoked') current=false
      return {path:[],files,focus:files[0]}
    }}
    const Panel=new Function('FileFavorites','changeDirection',
      stripTypeScriptTypes('class Panel {\n'+methods.join('\n')+'\n}',{mode:'transform'})+'\nreturn Panel')(
        {bind:()=>shelf,bindShare:()=>assert.fail('personal shortcut must not use share login')},()=>0)
    let space='1'
    const view=Object.assign(new Panel(),{drive:true,stack:[],items:[],driveRead:1,folderStamp:1,personalTarget:entry.id,
      sharedTarget:'wrong',link:{platform:change==='ctfile'||change==='moved space'?'ctfile':'quark'},
      favoriteValid:()=>current,account:{readWorkspace:()=>space,list:async id=>{trips.push(id);return [entry.file]}},
      switchWorkspace:async id=>{space=id;if(change==='moved space')current=false;return true},
      history:{clear(){}},setDirection(){},clearSelection(){},toast(){},reveal:file=>reveal.push(file.id),
      failure:error=>assert.fail(error.message)})
    await view.bindFavorites()
    const success=['ok','ctfile'].includes(change)
    assert.deepEqual(trips,success||change==='revoked'?['0']:[],change)
    assert.deepEqual(opened,success?['saved']:[],change)
    assert.deepEqual(reveal,success?['doc']:[],change)
    assert.equal(view.personalTarget,'',change)
    if(change==='ctfile')assert.equal(space,'2')
  }
})

test('an authenticated Baidu folder without fs_id opens in place but never authorizes account writes',()=>{
  const {model,events}=panel()
  const folder={id:'/资料',name:'资料',folder:true,bytes:0}
  const file={id:'/文档.pdf',name:'文档.pdf',folder:false,bytes:32}
  const other={id:'/普通.pdf',name:'普通.pdf',folder:false,bytes:32,grant:'42'}
  const rows=[folder,file,other]
  const state={link:{platform:'baidu'},drive:true,account:model.owner,session:undefined,items:rows,visible:rows,
    stack:[],listingCurrent:()=>true,picking:false,searching:false,chosen:[],downloadable:()=>true}
  Object.assign(model,state)
  const invoke=(name,row)=>model.folderAction(model.folderStamp,name,row)
  assert.equal(model.liveFile(folder),undefined)
  assert.equal(model.readOnly([folder]),true)
  assert.equal(model.readOnly([{...folder,grant:'123'}]),false)
  assert.equal(model.movable([other],[folder]),false)
  assert.deepEqual(model.selectionRows(),[other])
  for (const row of [file,folder]){
    for (const name of ['多选','下载','移动','删除','重命名','分享','复制到','预览','收藏','下载到…']) invoke(name,row)
    invoke('打开',{...row})
    for(const patch of [{items:[...rows,{...row}]},{visible:[]},{listingCurrent:()=>false},{account:undefined},
      {session:{}},{picking:true},{searching:true}]){
      Object.assign(model,state,patch)
      invoke('打开',row)
      invoke('详情',row)
    }
    Object.assign(model,state)
  }
  assert.deepEqual(events,[])
  model.toast=text=>events.push(text)
  invoke('打开',file)
  assert.match(events.pop(),/百度.*刷新/)
  delete model.action
  model.load=path=>events.push(path)
  model.onCopy=text=>events.push(text)
  invoke('打开',folder)
  invoke('复制名称',file)
  invoke('详情',folder)
  assert.deepEqual(events,[[folder],file.name])
  assert.equal(model.target,folder)
  assert.ok(model.sheetVisible)
})

function searchVisit(kind) {
  const {model,events,owner,store}=panel(kind)
  const initial=[{id:'start',name:'Start',folder:true}]
  const rows=[{id:'one',name:'1',folder:true}]
  const parent={id:'p',name:'Photos',folder:true}, dir={id:'d',name:'Files',folder:true}
  const file={id:'id',name:'name.pdf',bytes:130,folder:false}
  const subdir={id:'sub',name:'More',folder:true}
  const tree={'0':[parent],p:[dir,file],d:[subdir],sub:[]}
  const visits=[]
  const back=()=>false
  owner.list=async id=>{visits.push(id);return tree[id]}
  delete model.stopSearch
  Object.assign(model,{searching:true,searchBack:back,stack:initial,items:rows,scrollOffset:135,
    listingCurrent:()=>true,highlight:'',reveal(){},failure(err){events.push(err.message)}})
  return {model,events,owner,store,parent,file,dir,subdir,visits,initial,rows,back,tree}
}

function mediaHit(video=false){
  const view=searchVisit(()=>video?'media':'preview')
  const {model,events,owner,file,tree,store}=view
  if(video)file.name='movie.mp4'
  const state={active:true,requests:[],closed:[],attempts:[],read:async id=>tree[id]}
  store.watching=()=>()=>state.active
  owner.forkReader=()=>{
    const visitor={forkReader:owner.forkReader,close:()=>state.closed.push(visitor),
      list:async id=>{state.requests.push(id);return state.read(id)}}
    return visitor
  }
  model.downloadable=()=>true
  model.onPrepareMedia=(title,preview,load)=>{
    assert.equal(title,file.name)
    assert.equal(preview,!video)
    events.push('page')
    state.load=load
  }
  model.preview=async(row,login,attempt)=>{
    assert.equal(login,false)
    assert.equal(attempt,state.attempts.at(-1))
    assert.equal(row.id,file.id)
    events.push('media')
  }
  state.start=()=>{
    const attempt={current:()=>!attempt.gone,dismiss:()=>{attempt.gone=true;events.push('dismiss')}}
    state.attempts.push(attempt)
    return state.load(attempt)
  }
  return {...view,state}
}

test('search taps enter the destination before re-reading the path and retry there with fresh rows',async()=>{
  for(const action of ['打开','预览','播放']){
    const {model,owner,events,parent,file,tree,state}=mediaHit(action==='播放')
    await model.openHit(action,[parent],file)
    assert.deepEqual(events,['page'])
    assert.deepEqual(state.requests,[])
    assert.equal(model.busy,false)
    state.read=async id=>{if(id==='p')throw Error('private // URL');return tree[id]}
    await state.start()
    assert.ok(state.attempts[0].problem)
    assert.doesNotMatch(state.attempts[0].problem,/private/)
    assert.deepEqual(events,['page'])
    assert.equal(model.account,owner)
    state.read=async id=>tree[id]
    await state.start()
    assert.deepEqual(state.requests,['0','p','0','p'])
    assert.deepEqual(events,['page','media'])
    assert.equal(model.searching,true)
    assert.equal(model.searchOrigin.owner,owner)
    model.previous(false)
    assert.equal(model.account,owner)
    assert.equal(state.closed.length,2)
  }
})

test('back during search revalidation releases only the pending reader and blocks stale replies and account changes',async()=>{
  const {model,parent,file,owner,events,state,tree,initial}=mediaHit()
  await model.openHit('预览',[parent],file)
  let resume
  state.read=()=>new Promise(resolve=>{resume=resolve})
  const old=state.start()
  const attempt=state.attempts[0]
  attempt.gone=true
  attempt.cancel()
  assert.equal(model.busy,false)
  assert.equal(model.stack,initial)
  assert.equal(state.closed.length,1)
  state.read=async id=>tree[id]
  await model.openHit('预览',[parent],file)
  await state.start()
  resume(tree[0])
  await old
  assert.deepEqual(events,['page','page','media'])
  assert.deepEqual(state.requests,['0','0','p'])
  assert.equal(model.searchOrigin.owner,owner)
  state.active=false
  await state.start()
  assert.deepEqual(events,['page','page','media','dismiss'])
  assert.equal(state.requests.length,3)
})

test('an expired search read returns to the original finder before login and a changed file never reaches the player',async()=>{
  for(const reason of ['expired','blocked','replaced']){
    const {model,events,parent,file,tree,state}=mediaHit()
    state.read=async id=>{
      if(id==='0')return tree[id]
      if(reason==='expired')throw Error('expired')
      return [{...file,downloadBlocked:reason==='blocked',bytes:reason==='replaced'?file.bytes+1:file.bytes}]
    }
    await model.openHit('预览',[parent],file)
    await state.start()
    assert.deepEqual(events,reason==='expired'?['page','dismiss','expired']:['page'])
    assert.equal(model.busy,false)
    assert.equal(state.closed.length,1)
  }
})

test('a cancelled search preview or stale account cannot expire the current owner when the old ticket fails',async()=>{
  for(const reason of ['back','switch','expired']){
    const {model,events,owner,parent,file,initial,state,store}=mediaHit(true)
    let fail,enter
    const started=new Promise(resolve=>{enter=resolve})
    const delayed=new Promise((_,reject)=>{fail=reject})
    class Session {cancel(){}}
    model.preview=new Function('AccountStore','DriveLogin','kind','ShareSession','originalFile',
      stripTypeScriptTypes('class View {\n'+method('preview')+'\n}',{mode:'transform'})+
      ';return View.prototype.preview')(store,{expired:err=>err.message==='expired'},()=> 'media',Session,
        async()=>{enter();return delayed})
    await model.openHit('播放',[parent],file)
    const pending=state.start()
    await started
    if(reason==='back'){
      state.attempts[0].gone=true
      state.attempts[0].cancel()
      assert.equal(model.account,owner)
      assert.equal(model.stack,initial)
      assert.equal(state.closed.length,1)
    }
    if(reason==='switch')state.active=false
    fail(Error('expired'))
    await pending
    assert.equal(model.pending,false)
    assert.deepEqual(events,reason==='expired'?['page','dismiss','expired']:reason==='back'?['page']:['page','dismiss'])
  }
})

test('a share login challenge waits for the finder to reappear and cannot reopen login after another back',async()=>{
  for(const leave of [false,true]){
    const {model,parent,file,state,events}=mediaHit()
    let resume
    const wait=new Promise(resolve=>{resume=resolve})
    const session={fork:()=>({loginRequired:true,list:async()=>{throw Error('expired')},cancel(){}})}
    Object.assign(model,{drive:false,account:undefined,session,nativeDrive:()=>true,
      whenVisible:()=>wait,requestLogin:()=>events.push('login')})
    await model.openHit('预览',[parent],file)
    const pending=state.start()
    await new Promise(resolve=>setImmediate(resolve))
    assert.deepEqual(events,['page','dismiss'])
    if(leave)model.previous(false)
    resume(true)
    await pending
    assert.equal(model.busy,false)
    assert.deepEqual(events,leave?['page','dismiss']:['page','dismiss','login'])
  }
})

test('preview, then locate, keeps one finder and restores its original folder and offset without relisting', async()=>{
  const {model,events,parent,file,initial,rows,back,visits}=searchVisit()
  const trail=model.history
  await model.openHit('打开',[parent],file)
  assert.equal(model.searching,true)
  assert.equal(model.searchBack,back)
  assert.equal(events[0][0],'打开')
  assert.equal(model.stack[0],parent)
  await model.openHit('定位',[parent],file)
  assert.equal(model.searching,false)
  assert.equal(model.stack[0],parent)
  assert.equal(model.previous(false),true)
  assert.equal(model.searching,true)
  assert.equal(model.searchBack,back)
  assert.equal(model.stack,initial)
  assert.equal(model.items,rows)
  assert.equal(model.scrollOffset,135)
  assert.equal(model.history,trail)
  assert.equal(model.previous(false),true)
  assert.equal(model.searching,false)
  assert.equal(model.searchBack,undefined)
  assert.deepEqual(visits,['0','p','0','p'])
})

test('a folder opened from search still walks back through deeper children before its search results',async()=>{
  const {model,parent,dir,subdir,initial,visits}=searchVisit()
  await model.openHit('打开',[parent],dir)
  assert.deepEqual(model.stack,[parent,dir])
  assert.equal(model.searching,false)
  await model.load([parent,dir,subdir])
  assert.equal(model.previous(false),true)
  assert.equal(model.searching,false)
  assert.deepEqual(model.stack,[parent,dir])
  assert.equal(model.previous(false),true)
  assert.equal(model.stack,initial)
  assert.equal(model.searching,true)
  assert.deepEqual(visits,['0','p','d','sub'])
})

test('a stale, failed or cancelled lookup never dismisses the finder or opens a late result',async()=>{
  for(const reason of ['fail','changed','back']){
    const {model,owner,parent,file,initial,events,back}=searchVisit()
    let resume
    owner.list=async()=>{if(reason==='fail')throw Error('read failed')
      if(reason==='changed')return []
      return new Promise(resolve=>{resume=resolve})}
    const pending=model.openHit('预览',[parent],file)
    if(reason==='back'){
      assert.equal(model.previous(false),true)
      resume([parent])
    }
    await pending
    assert.equal(model.stack,initial)
    assert.equal(model.searching,true)
    assert.equal(model.searchBack,back)
    assert.equal(model.busy,false)
    assert.equal(events.length,reason==='back'?0:1)
  }
})

test('a returned share result releases its reader and never restores a changed account',async()=>{
  for(const changed of [false,true]){
    const {model,parent,file,initial,tree}=searchVisit()
    const closed=[]
    let active=true
    const child={cancel:()=>closed.push('hit'),list:async id=>tree[id||'0']}
    const origin={fork:()=>child,cancel:()=>closed.push('origin')}
    Object.assign(model,{drive:false,account:undefined,session:origin,listingCurrent:()=>active})
    await model.openHit('定位',[parent],file)
    assert.equal(model.session,child)
    assert.deepEqual(closed,[])
    active=!changed
    assert.equal(model.previous(false),true)
    assert.equal(model.searching,!changed)
    assert.deepEqual(closed,[changed?'origin':'hit'])
    assert.equal(model.session,changed?child:origin)
    assert.equal(model.stack===initial,!changed)
  }
})

test('leaving a share lookup stops its own reader before a late answer and never stops a newer lookup',async()=>{
  for (const cancel of ['back','exit','switch']) {
    const {model,parent,file,tree,initial}=searchVisit()
    const closed=[], pending=[]
    const origin={cancel:()=>closed.push('origin'),fork(){
      const id=pending.length
      return {cancel:()=>closed.push(id),list:async key=>key?tree[key]:new Promise(resolve=>pending.push(resolve))}
    }}
    Object.assign(model,{drive:false,account:undefined,session:origin})
    const first=model.openHit('定位',[parent],file)
    if(cancel==='switch') {
      model.mode='账号'
      model.terms={clear(){}}
      model.changeAccount('quark','switch')
      assert.deepEqual(closed.sort(),[0,'origin'])
      pending[0](tree[0])
      await first
      assert.equal(model.session,undefined)
      assert.deepEqual(model.stack,[])
      assert.equal(closed.length,2)
      continue
    }
    if(cancel==='exit')model.stopSearch(true)
    else model.previous(false)
    assert.deepEqual(closed,[0])
    assert.equal(model.busy,false)
    assert.equal(model.session,origin)
    assert.equal(model.stack,initial)
    model.searching=true
    const second=model.openHit('定位',[parent],file)
    pending[0](tree[0])
    await first
    assert.equal(model.busy,true)
    assert.deepEqual(closed,[0])
    pending[1](tree[0])
    await second
    assert.deepEqual(closed,[0])
    assert.equal(model.busy,false)
    model.previous(false)
    assert.deepEqual(closed,[0,1])
    assert.equal(model.session,origin)
  }
})

test('returning from search restores late Lanzou pages, including failures that need a retry',async()=>{
  for(const outcome of ['done','more','retry']){
    const {model,parent,file,tree,rows}=searchVisit()
    let end, more=true
    const combined=rows.concat([file])
    const child={cancel(){},list:async key=>tree[key||'0']}
    const origin={fork:()=>child,cancel(){},hasMoreLanzou:()=>more,async nextLanzouPage(){
      await new Promise(resolve=>{end=resolve})
      if(outcome==='retry')throw Error('offline')
      more=outcome==='more'
      return combined
    }}
    Object.assign(model,{drive:false,account:undefined,link:{platform:'lanzou'},session:origin,
      pageState:'more',searching:false})
    model.pages.set(origin,{rows,state:'more',current:model.listingCurrent})
    const paging=model.nextPage(model.folderStamp,true)
    assert.equal(model.pageState,'loading')
    model.searching=true
    await model.openHit('定位',[parent],file)
    assert.equal(model.session,child)
    end()
    await paging
    model.previous(false)
    model.previous(false)
    assert.equal(model.session,origin)
    assert.equal(model.pageState,outcome==='done'?'':outcome)
    assert.equal(model.items,outcome==='retry'?rows:combined)
    if(outcome==='retry'){
      origin.nextLanzouPage=async()=>{more=false;return combined}
      await model.nextPage(model.folderStamp,false)
      assert.equal(model.items,combined)
      assert.equal(model.pageState,'')
    }
  }
})

test('a changed folder never consumes the search origin, and a retry can still use it',async()=>{
  for(const name of ['下载','转存']){
    const {model,parent,dir,tree,initial,rows,events}=searchVisit()
    const closed=[]
    const origin={cancel:()=>closed.push('origin'),fork:()=>({
      cancel:()=>closed.push('hit'),list:async key=>tree[key||'0']})}
    Object.assign(model,{drive:false,account:undefined,session:origin,canShare:()=>true,
      toast:message=>events.push(message)})
    const history=model.history
    await model.openHit(name,[parent],{...dir,modified:4})
    assert.match(events.pop(),/变化/)
    assert.deepEqual(closed,['hit'])
    assert.equal(model.searching,true)
    assert.equal(model.stack,initial)
    assert.equal(model.items,rows)
    assert.equal(model.history,history)
    assert.equal(model.session,origin)
    await model.openHit('定位',[parent],dir)
    model.previous(false)
    assert.deepEqual(closed,['hit','hit'])
    assert.equal(model.session,origin)
  }
})

test('ordinary search taps and both download commands keep the finder and original directory',async()=>{
  for(const name of ['打开','下载','下载到…']){
    const {model,parent,file,initial,rows,events,back}=searchVisit()
    file.name='application.hap'
    delete model.action
    Object.assign(model,{downloadable:()=>true,downloadBatch:async([item],after,groups,destination)=>{
      events.push([item,!!destination,model.stack[0]])
      return true
    }})
    await model.openHit(name,[parent],file)
    assert.deepEqual(events,[[file,name==='下载到…',parent]])
    assert.equal(model.searching,true)
    assert.equal(model.searchBack,back)
    model.previous(false)
    assert.equal(model.stack,initial)
    assert.equal(model.items,rows)
    assert.equal(model.scrollOffset,135)
  }
})

test('batch download ends selection only for an accepted request in the original active finder',async()=>{
  for(const name of ['下载','下载到…']){
    for(const outcome of ['ok','cancel','account','exit']){
      const {model,parent,file,dir,initial,events,back}=searchVisit()
      const groups=[{path:[parent],files:[file]},{path:[],files:[dir]}]
      let done
      model.downloadBatch=(items,after,selected,choose)=>{
        assert.deepEqual(items,[file,dir])
        assert.equal(selected,groups)
        assert.equal(choose,name==='下载到…')
        return new Promise(resolve=>{done=resolve})
      }
      const pending=model.searchBatch(name,groups,()=>events.push('accepted'))
      assert.equal(model.searching,true)
      assert.equal(model.searchBack,back)
      assert.deepEqual(events,[])
      if(outcome==='account')model.listingCurrent=()=>false
      if(outcome==='exit')model.stopSearch()
      done(outcome!=='cancel')
      await pending
      assert.deepEqual(events,outcome==='ok'?['accepted']:[])
      assert.equal(model.stack,initial)
      assert.equal(model.searching,outcome!=='exit')
    }
  }
})

test('a search download reports failures where the user is, toasts once on success and stays silent on picker cancellation',async()=>{
  const folder=readFileSync(new URL('../entry/src/main/ets/transfers/Folder.ts',import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const source=[folder,'class Download {',method('downloadBatch'),method('finishScan'),'}'].join('\n')
  for(const outcome of ['success','error','cancel','partial']){
    const {model,file,events,store}=searchVisit()
    const selection=outcome==='partial'?[file,{...file,id:'other'}]:[file]
    let plans=0
    const queue={options:()=>({}),pickFolder:async()=>undefined,finishBatch:()=>true,
      async planOriginal(){
        plans++
        if(outcome==='error'||plans>1)throw Error('网盘请求失败')
        return true
      }}
    store.downloadOwner=async()=> 'owner'
    const Download=new Function('AccountStore','Queue','kind','DriveLogin','util','touchFeedback','ShareSession',
      stripTypeScriptTypes(source,{mode:'transform'})+';return Download')(store,queue,()=> 'file',
        {expired:()=>false},{generateRandomUUID:()=> 'batch'},()=>{},class {cancel(){}})
    model.account.forkReader=()=>({close(){},downloadSelection:async()=>selection})
    model.finishScan=Download.prototype.finishScan
    model.toast=message=>events.push(message)
    const added=await Download.prototype.downloadBatch.call(model,selection,false,[],outcome==='cancel')
    assert.equal(added,['success','partial'].includes(outcome))
    if(outcome==='partial')assert.match(events[0],/加入 1 个文件.*1 项未加入.*网盘请求失败/)
    else assert.deepEqual(events,outcome==='success'?['已加入下载列表']:outcome==='error'?['网盘请求失败']:[])
    assert.equal(model.scanning,false)
    assert.equal(model.searching,true)
  }
})

test('a transfer may revoke the expired owner under a covering route but sign-in waits for that same visible panel',async()=>{
  for(const mode of ['return','switched','dismiss','lost','replaced','logout']){
    const {model,owner,store,events}=panel()
    let resume,revoked=false
    store.expire=async()=>{revoked=true}
    store.canRelogin=()=>true
    store.watching=()=>()=>mode!=='switched'
    store.expiredOwner=()=>mode!=='logout'
    model.whenVisible=()=>new Promise(done=>{resume=done})
    model.showWeb=async()=>events.push('login')
    const exit=model.expired(owner)
    await new Promise(done=>setImmediate(done))
    assert.equal(revoked,true)
    assert.deepEqual(events,[])
    if(mode==='dismiss') model.disposed=true
    if(mode==='replaced') model.account={}
    resume(mode!=='lost')
    await exit
    assert.deepEqual(events,mode==='return'?['login']:[])
  }
})

test('long press and multiselect deny edits in a read-only workspace even for a row with no readOnly flag', () => {
  const source = readFileSync(new URL('../entry/src/main/ets/cloud/DirectoryList.ets',import.meta.url),'utf8')
  const editable = source.match(/^  private editable\(file: DriveFile\)[^]*?\n  }/m)[0]
  const only = readFileSync(new URL('../entry/src/main/ets/cloud/FileControls.ets',import.meta.url),'utf8')
    .match(/function browseOnlyEntry\([^]*?\n\}/)[0]
  const List = new Function(stripTypeScriptTypes(only+'\nclass List {\n'+editable+'\n}',{mode:'transform'})+';return List')()
  const {model,owner}=panel()
  model.stack=[]
  model.link.platform='ctfile'
  const writable={id:'1',name:'entry',folder:true}, other={id:'2',name:'docs',folder:true}
  const locked={...other,readOnly:true}
  for(const space of ['', 'personal']){
    owner.uploadSpace=()=>space
    const list=Object.assign(new List(),{drive:true,platform:'ctfile',familyPath:[],writable:!model.readOnly()})
    assert.equal(list.editable(writable),!!space)
    assert.equal(list.editable(locked),false)
    model.visible=[writable,locked]
    model.beginSelection([writable])
    assert.equal(model.selectedWritable(),!!space)
    model.beginSelection([writable,locked])
    assert.equal(model.selectedWritable(),false)
    model.visible=[writable,other]
    assert.equal(model.selectedWritable(),!!space)
    model.visible=[writable]
    assert.equal(model.selectedWritable(),false,'a partial match cannot act on a subset')
  }
})

test('cancelled metadata reads cannot replace the active reader, even if the provider finishes after Back',async()=>{
  for(const platform of ['weiyun','pan123','wopan']) for(const mode of ['cancel','reject','changed']){
    const {model,owner,tree,initial,rows,parent,file,events}=searchVisit()
    const state=[]
    let late
    const original=owner.list
    const reader={list:async id=>{
      if(id==='0')return tree['0']
      if(mode==='reject')throw Error('unavailable')
      if(mode==='changed')return [{...file,listedVersion:'other'}]
      return new Promise(resolve=>{late=()=>resolve(tree.p)})
    },close:()=>state.push('closed')}
    owner.forkReader=()=>reader
    owner.list=async id=>{state.push('changed-active');return original(id)}
    model.link.platform=platform
    if(mode==='changed')file.listedVersion='v1'
    const result=model.openHit('详情',[parent],file)
    if(mode==='cancel'){
      await new Promise(resolve=>setImmediate(resolve))
      model.previous(false)
      assert.deepEqual(state,['closed'])
      model.previous(false)
      late()
    }
    await result
    assert.deepEqual(state,['closed'])
    assert.equal(model.account,owner)
    assert.equal(model.stack,initial)
    assert.equal(model.items,rows)
    assert.equal(events.some(event=>Array.isArray(event)),false)
  }
})

test('a successful search visit owns the exact reader that issued its rows and restores the original on Back',async()=>{
  for(const platform of ['weiyun','pan123','wopan']){
    const {model,owner,tree,parent,file,initial}=searchVisit()
    const closed=[]
    let count=0
    const fork=()=>{
      const id=++count
      return {id,forkReader:fork,close:()=>closed.push(id),list:async key=>tree[key]}
    }
    Object.assign(owner,{id:0,close:()=>closed.push(0),forkReader:fork})
    model.link.platform=platform
    await model.openHit('详情',[parent],file)
    assert.equal(model.account.id,1)
    assert.deepEqual(closed,[])
    await model.openHit('定位',[parent],file)
    assert.equal(model.account.id,2)
    assert.deepEqual(closed,[1])
    model.previous(false)
    assert.equal(model.stack,initial)
    assert.equal(model.account,owner)
    assert.deepEqual(closed,[1,2])
    await model.openHit('详情',[parent],file)
    model.stopSearch()
    assert.equal(model.account.id,3)
    assert.deepEqual(closed,[1,2,0])
  }
})

test('a previously confirmed delete cannot follow a moved object or remove a replacement following search',async()=>{
  for(const platform of ['weiyun','pan123'])for(const mode of ['ok','moved','version','renamed','exit','back']){
    const {model,owner,parent,file,events}=searchVisit()
    const row={...file,listedParent:parent.id,listedVersion:platform==='pan123'?'a':undefined}
    const fresh={...row}
    if(mode==='version'){
      if(platform==='pan123')fresh.listedVersion='b'
      else fresh.modified=112233
    }
    if(mode==='renamed')fresh.name='replacement'
    const writes=[],requests=[]
    let dialog,closed=0
    const move=()=>{model.stack=[{...parent,id:'different'}];model.folderStamp++}
    const writer={close(){closed++},async list(id){
      requests.push(id)
      if(id==='0')return [parent]
      if(mode==='exit')model.disposed=true
      return mode==='moved'?[]:[fresh]
    },async remove(rows){writes.push(rows)}}
    Object.assign(owner,{forkReader:()=>writer,remove:async rows=>writes.push('stale')})
    Object.assign(model,{stack:[parent],searching:false,link:{platform},items:[row],loadDrive:async()=>{},
      getUIContext:()=>({showAlertDialog:options=>{dialog=options}})})
    model.remove([{...row}])
    if(mode==='back')move()
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    if(mode==='ok'){
      assert.equal(writes.length,1)
      assert.equal(writes[0][0],fresh)
    }else assert.deepEqual(writes,[],platform+' '+mode)
    assert.deepEqual(requests,mode==='back'?[]:['0',parent.id])
    assert.equal(closed,mode==='back'?0:1)
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(writes.length,mode==='ok'?1:0)
  }
})

test('Weiyun cancelled search and deletion use different readers and never submit the other parent',async()=>{
  const {Weiyun}=loadDrive(['drives/Session.ets','drives/Weiyun.ets'],['Weiyun'])
  const reply=body=>({ret:0,data:{rsp_header:'{"retcode":0}',rsp_body:JSON.stringify({RspMsg_body:body})}})
  const profile=reply({uin:'19',main_dir_key:'ROOT'})
  const root=reply({dir_list:[{dir_key:'start',dir_name:'Start'},{dir_key:'p',dir_name:'Photos'}],finish_flag:true})
  const listed=reply({file_list:[{file_id:'id',filename:'name.pdf',file_size:'130'}],finish_flag:true})
  const path=reply({items:[{dir_key:'start',pdir_key:'ROOT'}]})
  const reader=(...pages)=>{
    const {drive,calls}=driveFixture(Weiyun,'weiyun',[profile,...pages],{cookie:true})
    return {calls,close(){},list:id=>drive.list(id),remove:rows=>drive.change(rows)}
  }
  for(const moved of [false,true]){
    const {model,owner,parent,file,events}=searchVisit()
    const active=reader(listed)
    const started=Promise.withResolvers(), delayed=Promise.withResolvers()
    const visit=reader(root,()=>{started.resolve();return delayed.promise})
    const writer=reader(root,moved?reply({finish_flag:true}):listed,path,reply({}))
    const forks=[visit,writer]
    Object.assign(owner,active,{forkReader:()=>forks.shift()})
    let dialog
    Object.assign(model,{link:{platform:'weiyun'},items:await owner.list('start'),loadDrive:async()=>{},
      getUIContext:()=>({showAlertDialog:options=>{dialog=options}})})
    const hit=model.openHit('详情',[parent],{...file,listedParent:'p'})
    await started.promise
    model.previous(false)
    model.previous(false)
    delayed.resolve(listed)
    await hit
    assert.equal(model.account,owner)
    model.remove(model.items)
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(active.calls.length,2)
    assert.equal(visit.calls.length,3)
    assert.equal(writer.calls.length,moved?3:5)
    if(moved){
      assert.match(events.join(' '),/已变化，请刷新/)
    }else{
      const args=JSON.parse(writer.calls.at(-1).payload.req_body).ReqMsg_body['.weiyun.DiskDirFileBatchDeleteExMsgReq_body']
      assert.equal(args.file_list[0].pdir_key,'start')
    }
  }
})

test('a background refresh or remote file replacement cannot authorize an old Wopan deletion',async()=>{
  const {Wopan}=loadDrive(['drives/Wopan.ets'],['Wopan'],{
    woHash,AccountStore:{valid:()=>true,confirm:async()=>true},
    woEnvelope:async raw=>raw,woHeader:async(key,channel)=>({key,channel})
  })
  const success=DATA=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA}})
  const listing=fid=>success({files:[{id:'42',fid,fileName:'work.bin',type:'1',size:37,createTime:1735689600}]})
  for(const stage of ['dialog','remote','unchanged']){
    const {model,owner,events}=panel()
    const active=driveFixture(Wopan,'wopan',[listing('initial'),listing(stage==='dialog'?'other':'initial'),success({}),success({files:[]})])
    const fresh=driveFixture(Wopan,'wopan',[listing(stage==='remote'?'other':'initial'),success({})])
    let dialog
    Object.assign(owner,{list:p=>active.drive.list(p),remove:items=>active.drive.change(items),
      forkReader:()=>({close:()=>fresh.drive.close(),list:p=>fresh.drive.list(p),remove:items=>fresh.drive.change(items)})})
    const rows=await owner.list('0')
    Object.assign(model,{stack:[],items:rows,link:{platform:'wopan'},listingCurrent:()=>true,
      getUIContext:()=>({showAlertDialog:o=>{dialog=o}}),failure:err=>events.push(err.message)})
    model.remove([rows[0]])
    await model.loadDrive([],true)
    assert.equal(!model.liveFile(rows[0]),stage==='dialog')
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    const ops=r=>r.calls.map(c=>c.payload.header.key)
    assert.ok(!ops(active).includes('DeleteFile'),stage)
    assert.deepEqual(ops(fresh),stage==='dialog'?[]:stage==='remote'?['QueryAllFiles']:['QueryAllFiles','DeleteFile'])
    if (stage!=='unchanged') assert.match(events.join(' '),/刷新/)
  }
})

test('a stale long-press confirmation checks the entire visible selection on each drive',async()=>{
  const providers=readFileSync(new URL('../entry/src/main/ets/core/Providers.ts',import.meta.url),'utf8')
  const names=[...providers.matchAll(/\{ id: '([^']+)', label:/g)].map(m=>m[1])
  assert.equal(names.length,17)
  for(const platform of names){
    const {model,owner,events}=panel()
    const items=['1','2'].map(id=>({id,name:'name'+id,folder:false,bytes:3,grant:'g'+id,spaceId:'1'}))
    let dialog,writes=0
    Object.assign(owner,{remove:async()=>{writes++},uploadSpace:()=> '1',forkReader:()=>{throw Error('stale selection reached reader')}})
    Object.assign(model,{link:{platform},items,stack:[],listingCurrent:()=>true,loadDrive:async()=>{},
      getUIContext:()=>({showAlertDialog:o=>{dialog=o}}),failure:err=>events.push(err.message)})
    model.remove(items.map(row=>({...row})))
    model.items=[items[0],{...items[1],...(platform==='baidu'?{grant:'new'}:{readOnly:true})}]
    dialog.secondaryButton.action()
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(writes,0,platform)
    assert.ok(!events.some(e=>String(e).includes('reached reader')),platform)
  }
})

test('the 123 move sheet cannot forget an ambiguous ID seen while choosing the destination',async()=>{
  for(const conflict of [true,false]){
    const {model,events}=panel()
    const page=(...InfoList)=>({code:0,data:{InfoList}})
    const root=page({FileId:42,FileName:'work.pdf',Type:0,Size:1234,Etag:'0'.repeat(32),S3KeyFlag:'s'},
      {FileId:9,FileName:'target',Type:1})
    const child=page({FileId:conflict?42:43,FileName:'elsewhere',Type:1})
    const ports=[]
    const {Personal,Pan123,destinationIssue}=loadDrive(['drives/Pan123.ets','Personal.ets'],
      ['Personal','Pan123','destinationIssue'],{
        AccountStore:{valid:()=>true},createAdapter:login=>new Pan123(login,ports.shift())
      })
    const source=driveFixture(Pan123,'pan123',[root,child])
    const isolated=driveFixture(Pan123,'pan123',[root,{code:0}])
    ports.push(source.drive.http,isolated.drive.http)
    const account=new Personal('pan123',source.login)
    const rows=await account.list('0')
    const [item,dest]=rows
    Object.assign(model,{account,stack:[],items:rows,link:{platform:'pan123'},listingCurrent:()=>true,
      loadDrive:async()=>{},failure:err=>events.push(err.message)})
    await model.destination([item])
    const entries=await model.destinationOwner.list(dest.id)
    assert.equal(destinationIssue([item],'0',[dest],entries),'')
    await model.submitDestination(dest.id,dest,[dest])
    assert.equal(source.calls.length,2)
    const moves=isolated.calls.filter(c=>c.url.pathname==='/b/api/file/mod_pid')
    assert.equal(moves.length,conflict?0:1)
    if (conflict) assert.match(events.join(' '),/刷新|核对/)
    else assert.deepEqual(moves[0].payload.fileIdList,[{FileId:42}])
    account.close()
  }
})
