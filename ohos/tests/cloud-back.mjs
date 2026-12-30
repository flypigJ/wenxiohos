import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { changeDirection, fileKey } from '../entry/src/main/ets/cloud/Files.ts'

const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
const index = read('pages/Index.ets')
const cloud = read('cloud/CloudPanel.ets')
const finder = read('cloud/DirectoryFinder.ets')
const favorites = read('cloud/SavedFiles.ets').split('  @Builder')[0].replace(/^import .+$/gm, '')
  .replace(/@Component\s+export struct SavedFiles/, 'class SavedFiles').replace(/@(State|Link) /g, '') + '}'
const SavedFiles = new Function(stripTypeScriptTypes(favorites,{mode:'transform'})+'\nreturn SavedFiles')()
const methods = (source, names) => names.split(' ').map(name => {
  const start = source.search(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'))
  assert.notEqual(start, -1, name)
  return source.slice(start, source.indexOf('\n  }', start) + 4)
}).join('\n')
const back = index.match(/\.onBackPressed\(([^]*?)\)\s*\.onShown/)[1]
const binding = index.match(/onBackReady: (\(handler:.+?this\.bindCloudBack\(handler\)),/)[1]
const trail = read('cloud/DirectoryTrail.ets').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const code = [trail, 'class Index {',
  methods(index, 'bindCloudBack systemCloudBack onBackPress go routeBack syncRoute switchTab chooseDrive drive open'),
  'navBack(name: string){ return (' + back + ')() }', 'binding(){ return ' + binding + ' }', '}',
  'class Panel {', methods(cloud, 'aboutToAppear aboutToDisappear previous closeWeb enterDrive load loadDrive parent ' +
    'setDirection clearSelection beginSelection presentSheet closeSheet finishSheet stopSearch finishVisit returnToSearch'), '}',
  'class Finder {', methods(finder,'aboutToAppear endSelection readHistory changeHistory showHistory'), '}'].join('\n')
const load = new Function('changeDirection','fileKey','DriveLogin','ShareSession','AccountStore','Presence','hostOf',
  'UploadQueue','touchFeedback','nativeManagement','libraryLink','canList','DirectoryCache',
  stripTypeScriptTypes(code,{ mode:'transform' }) + '\nreturn {Index,Panel,DirectoryTrail,Finder}')
const tick = () => new Promise(done => setImmediate(done))

function host() {
  const names = [], reads = [], popped = []
  const provider = {id:'quark', label:'夸克网盘'}
  class Session {
    fork(){return new Session()}
    async list(id){reads.push(id);return []}
    cancel(){this.closed=true}
  }
  const owner = {async list(id){reads.push(id);return []},async connect(){},close(){}}
  const {Index,Panel,DirectoryTrail,Finder}=load(changeDirection,fileKey,{open:async()=>owner},Session,
    {watching:()=>()=>true},{Active:1},()=>'',{supports:()=>false},()=>{},()=>true,()=>undefined,()=>true,class{})
  const page=Object.assign(new Index(),{
    tab:0,page:'',mediaUrl:'',openRevision:0,raw:'',loginState:{state:()=>1},stopCommand(){},refreshAccounts(){},
    routes:{getAllPathName:()=>names.slice(),size:()=>names.length,pushPathByName:key=>names.push(key),
      pop:()=>popped.push(names.pop())}
  })
  async function mount(personal) {
    if(personal) page.chooseDrive(provider)
    else await page.open({platform:provider.id,manualCode:true})
    assert.equal(page.personal,personal)
    assert.equal(page.web,false)
    const panel=Object.assign(new Panel(),{
      link:page.selected,personal,web:false,drive:false,driveRead:0,folderStamp:0,refreshingStamp:-1,
      stack:[],items:[],scrollOffset:0,terms:{bind(){},clear(){}},history:new DirectoryTrail(),pages:new WeakMap(),
      onBackReady:page.binding(),onClose:()=>page.routeBack('cloud'),nativeDrive:()=>true,
      stopLogin(){},stopBatch(){},accountInfo:()=>'ready',bindFavorites(){},capacity(){},onPresence(){},
      getUIContext:()=>({animateTo:(_,action)=>action()})
    })
    panel.aboutToAppear()
    await tick()
    assert.equal(panel.drive,personal)
    assert.equal(panel.error,'')
    return panel
  }
  return {page,names,reads,popped,mount,Finder,owner}
}

test('system back unwinds each personal and shared folder before closing its own route on the original tab',async()=>{
  for(const personal of [true,false]){
    for(const fromEntry of [true,false]){
      const {page,names,reads,popped,mount}=host()
      page.switchTab(3)
      page.switchTab(personal ? 1 : 0)
      if(!personal) page.go('search')
      const view=await mount(personal)
      const root=view.session
      view.scrollOffset=12
      await view.load([{id:'a'}])
      const first=view.session
      view.scrollOffset=48
      await view.load([...view.stack,{id:'b'}])
      const second=view.session
      const press=()=>fromEntry?page.onBackPress():page.navBack('cloud')
      for(const [depth,offset,session] of [[1,48,first],[0,12,root]]){
        assert.equal(press(),true)
        assert.equal(view.stack.length,depth)
        assert.equal(view.scrollOffset,offset)
        assert.equal(view.session,session)
        assert.equal(names.at(-1),'cloud')
        assert.deepEqual(popped,[])
      }
      assert.deepEqual(reads,[personal?'0':'','a','b'])
      if(!personal) assert.ok(first.closed && second.closed && !root.closed)
      assert.equal(press(),true)
      page.syncRoute()
      assert.deepEqual(popped,['cloud'])
      assert.deepEqual(names,personal?[]:['search'])
      assert.equal(page.tab,personal?1:0)
      assert.equal(page.page,personal?'':'search')
      view.aboutToDisappear()
    }
  }
})

test('sheet subpages, selection and search consume back before the directory changes',async()=>{
  const {page,mount,Finder,popped}=host()
  const view=await mount(false)
  await view.load([{id:'a'}])
  view.beginSelection([{id:'selected'}])
  view.presentSheet('目标')
  let inner=true
  view.destinationBack=()=>{const consumed=inner;inner=false;return consumed}
  assert.equal(page.navBack('cloud'),true)
  assert.equal(view.sheetVisible,true)
  assert.equal(page.onBackPress(),true)
  assert.equal(view.sheetVisible,false)
  assert.equal(view.picking,true)
  view.finishSheet()
  assert.equal(page.navBack('cloud'),true)
  assert.equal(view.picking,false)
  assert.deepEqual(view.chosen,[])
  const search=Object.assign(new Finder(),{recent:{open:async()=>{},mode:()=>'关闭',list:()=>[]},historyRound:0,filter(){},
    onBackReady:handler=>view.searchBack=handler,issuesOpen:true,picking:true,chosen:[1]})
  view.searching=true
  search.aboutToAppear()
  await search.historyPending
  assert.equal(search.historyBusy,false)
  assert.equal(page.onBackPress(),true)
  assert.equal(search.issuesOpen,false)
  assert.equal(search.picking,true)
  assert.equal(page.navBack('cloud'),true)
  assert.equal(search.picking,false)
  assert.equal(view.searching,true)
  assert.equal(page.onBackPress(),true)
  assert.equal(view.searching,false)
  assert.equal(view.stack.length,1)
  view.pending=true
  assert.equal(page.navBack('cloud'),true)
  assert.equal(view.stack.length,1)
  view.pending=false
  assert.equal(page.onBackPress(),true)
  assert.equal(view.stack.length,0)
  assert.deepEqual(popped,[])
})

test('only the folder browser and the full favorites library start large, compact editors preserve draft and write locks',async()=>{
  const {page,mount}=host()
  const view=await mount(true)
  for (const [mode,target,large] of [['目标',undefined,true],['复制到',{},false],['详情',{},false],['收藏',{},false]]) {
    view.target=target
    view.presentSheet(mode)
    assert.equal(view.largeSheet,large,mode)
    view.closeSheet()
    assert.equal(view.largeSheet,large,'do not replace the sheet during dismissal')
    view.finishSheet()
  }
  view.presentSheet('收藏')
  assert.equal(view.largeSheet,true)
  let release
  const changes=[]
  const saved=Object.assign(new SavedFiles(),{folders:[],rows:[],
    onBrowse:value=>{view.largeSheet=value},onBackReady:handler=>{view.destinationBack=handler},
    change:async op=>{changes.push(op);return new Promise(resolve=>{release=resolve})}})
  saved.aboutToAppear()
  saved.edit({id:'file',note:'keep me'})
  assert.equal(view.largeSheet,false)
  saved.editFolder()
  assert.equal(view.largeSheet,false)
  page.onBackPress()
  assert.equal(saved.page,'edit')
  assert.equal(saved.draft,'keep me')
  const write=saved.confirm()
  page.onBackPress()
  await saved.confirm()
  assert.equal(changes.length,1)
  assert.equal(view.sheetVisible,true)
  assert.equal(view.largeSheet,false)
  release(true)
  await write
  assert.equal(saved.page,'list')
  assert.equal(view.largeSheet,true)
  saved.edit({id:'file',note:''},true)
  assert.equal(view.largeSheet,false)
  page.onBackPress()
  assert.equal(view.largeSheet,true)
  page.onBackPress()
  assert.equal(view.sheetVisible,false)
})

test('late disposal of another panel cannot unregister the current drive, nor can covered routes consume its back',async()=>{
  const {page,mount,popped,names}=host()
  const previous=await mount(false)
  previous.previous()
  page.syncRoute()
  page.switchTab(1)
  const current=await mount(true)
  await current.load([{id:'a'}])
  await current.load([...current.stack,{id:'b'}])
  previous.aboutToDisappear()
  page.go('media')
  assert.equal(page.onBackPress(),false)
  assert.equal(page.navBack('cloud'),true)
  assert.equal(current.stack.length,2)
  assert.equal(names.at(-1),'media')
  page.routeBack('media')
  page.syncRoute()
  assert.equal(page.navBack('cloud'),true)
  assert.equal(current.stack.length,1)
  assert.equal(page.onBackPress(),true)
  assert.equal(current.stack.length,0)
  assert.deepEqual(popped,['cloud','media'])
  assert.equal(page.navBack('cloud'),true)
  assert.deepEqual(popped,['cloud','media','cloud'])
  page.syncRoute()
  assert.equal(page.tab,1)
  assert.equal(page.onBackPress(),true)
  assert.equal(page.tab,0)
  assert.equal(page.onBackPress(),false)
})

test('neither system entry mistakes an unmounted cloud route or an outstanding child read for the root',async()=>{
  const transition=host()
  transition.page.switchTab(1)
  transition.page.chooseDrive({id:'quark'})
  assert.equal(transition.page.onBackPress(),true)
  assert.equal(transition.page.navBack('cloud'),true)
  assert.deepEqual(transition.names,['cloud'])
  assert.deepEqual(transition.popped,[])
  assert.equal(transition.page.tab,1)
  for(const personal of [true,false]){
    const {page,mount,popped,owner}=host()
    const view=await mount(personal)
    await view.load([{id:'a'}])
    const result=Promise.withResolvers()
    if(personal){
      const list=owner.list
      owner.list=id=>id==='b'?result.promise:list(id)
    }else{
      view.session.fork=()=>({list:()=>result.promise,cancel(){}})
    }
    const load=view.load([...view.stack,{id:'b'}])
    assert.equal(view.busy,true)
    view.history.clear()
    assert.equal(page.navBack('cloud'),true)
    await tick()
    assert.equal(view.parent(),'a')
    assert.equal(view.busy,false)
    result.resolve([{id:'late'}])
    await load
    assert.deepEqual(view.items,[])
    assert.equal(view.parent(),'a')
    assert.equal(page.onBackPress(),true)
    await tick()
    assert.equal(view.stack.length,0)
    assert.deepEqual(popped,[])
  }
})

test('queued expiry is scoped to the visible personal page and a resume can open only the same expired profile', () => {
  const code = 'class Home {\n'+methods(index,'bindCloudLogin retryDownloadLogin')+
    '\n}\nclass Drive {\n'+methods(cloud,'expireOriginal')+'\n}'
  let current = true, handler
  const item = {tid:'selected',file:'reservation',platform:'quark',owner:'same'}
  const rows = [item]
  const providers = [{id:'quark'}]
  const queue = {onExpiredOriginal(fn) {handler=fn;return ()=>{handler=undefined}}, all:()=>rows}
  const store = {ownerId:()=> 'same',expiredOwner:(platform,id)=>current&&id==='same'&&platform==='quark'}
  const {Home, Drive}=new Function('Queue','AccountStore','providers',
    stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn { Home, Drive }')(queue,store,providers)
  const displayed = [], opened = [], account = {}, names=['cloud']
  const home=Object.assign(new Home(),{page:'cloud',tab:2,selected:{platform:'quark'},
    routes:{getAllPathName:()=>names},drive:(...args)=>opened.push(args)})
  const panel=Object.assign(new Drive(),{drive:true,account,link:{platform:'quark'},listingCurrent:()=>current,
    expired:value=>displayed.push(value)})
  const off = home.bindCloudLogin((...args)=>panel.expireOriginal(...args))
  const issue = () => handler('quark','same')
  assert.equal(issue(),true)
  assert.equal(handler('quark','old'),false)
  assert.equal(handler('baidu','same'),false)
  names.push('media')
  assert.equal(issue(),false)
  names.pop()
  home.mediaUrl='playing'
  assert.equal(issue(),false)
  home.mediaUrl=''
  current=false
  assert.equal(issue(),false)
  current=true
  for (const key of ['disposed','web','preparing']) {
    panel[key]=true
    assert.equal(issue(),false)
    panel[key]=false
  }
  panel.drive=false
  assert.equal(issue(),false)
  off()
  assert.deepEqual(displayed,[account])
  assert.equal(home.retryDownloadLogin(item),false)
  home.page=''
  current=false
  assert.equal(home.retryDownloadLogin(item),false)
  current=true
  assert.equal(home.retryDownloadLogin({...item,owner:'other'}),false)
  assert.equal(home.retryDownloadLogin({...item,file:'changed'}),false)
  home.tab=1
  assert.equal(home.retryDownloadLogin(item),false)
  home.tab=2
  assert.equal(home.retryDownloadLogin(item),true)
  assert.deepEqual(opened,[[providers[0],true,true,'same']])
})
