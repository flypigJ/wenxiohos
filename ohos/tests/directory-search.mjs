import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { driveFixture, loadDrive } from './support/drive.mjs'
import { woHash } from './support/wopan-hash.mjs'

const src=['../media/MediaFormat.ts','Files.ts','DirectorySearchModel.ts','DirectorySearch.ets',
  'uploads/UploadFile.ets','copy/CopyPolicy.ets','copy/ShareOrigin.ets','copy/ShareCopy.ets'].map(name=>
  readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('AccountStore','DriveLogin',stripTypeScriptTypes(src,{mode:'transform'})+
  '\nreturn {compareFiles, DirectoryCache, DirectoryHistory, DirectorySearch, restorableHit, directoryTypes, matchesDirectory, directorySelection, refreshSearchGroup,copySelection,shareCopySelection}')
const store={version:0,watching(platform){
  assert.notEqual(platform,'github')
  const version=this.version
  return ()=>version===this.version
}}
const {compareFiles,DirectoryCache,DirectoryHistory,DirectorySearch,restorableHit,directoryTypes,matchesDirectory,directorySelection,refreshSearchGroup,copySelection,shareCopySelection}=load(store,
  {expired:err=>err.message==='登录已过期，请重新登录'})
const file=(id,name=id)=>({id,name,folder:false,bytes:31,download:'',thumbnail:'https://example.org/t'})
const folder=(id,name=id)=>({id,name,folder:true,bytes:0,download:''})
const query=()=>({list:async()=>{throw Error('unexpected read')}})

test('personal search reuses clean metadata across keywords for 45 seconds without renewing the deadline or authorizing an old result',async t=>{
  t.mock.timers.enable({apis:['Date'],now:10000})
  const cache=new DirectoryCache('quark'),calls=[],items=[folder('d')]
  const row={...file('f','name.txt'),modified:20,exactBytes:true,readOnly:true,restoreBlocked:true}
  const reader={list:async id=>{calls.push(id);return id==='0'?items:[row]}}
  const run=word=>new DirectorySearch('quark',reader,undefined,cache).start([],items,word)
  const first=await run('name')
  assert.equal(first.groups[0].files[0].thumbnail,row.thumbnail)
  row.name='changed.txt'
  t.mock.timers.tick(44999)
  const result=await run('.txt')
  const hit=result.groups[0].files[0]
  assert.equal(hit.name,'name.txt')
  assert.equal(hit.thumbnail,undefined)
  assert.equal(hit.readOnly,true)
  assert.equal(hit.restoreBlocked,true)
  assert.deepEqual(calls,['d'])
  await assert.rejects(refreshSearchGroup('quark',result.groups[0],true,reader.list,()=>true),/已变化/)
  hit.name='edited.txt'
  assert.equal((await run('name')).matches,1)
  t.mock.timers.tick(1)
  assert.equal((await run('changed')).matches,1)
  assert.deepEqual(calls,['d','0','d','0','d'])
})

test('search cache never retains grants, URLs, custom response fields or share listings, and evicts the least recently read directory',async()=>{
  const cache=new DirectoryCache('quark')
  const row=file('f','name.txt')
  for(const change of [{grant:'x'}, {download:row.thumbnail}, {id:row.thumbnail}, {spaceId:row.thumbnail},
    {contentRevision:'x'}, {name:row.thumbnail}]) {
    cache.remember('d',[row,{...row,...change}])
    assert.equal(cache.read('d'),undefined)
  }
  cache.remember('d',[{...row,other:row.thumbnail}])
  assert.equal(JSON.stringify(Array.from(cache.pages.values())).includes(row.thumbnail),false)
  let reads=0
  const share={fork:()=>({list:async()=>{reads++;return [row]},cancel(){}})}
  for(let i=0;i<2;i++){
    const result=await new DirectorySearch('quark',undefined,share,cache).start([],[folder('d')],'name')
    assert.equal(result.groups[0].files[0].thumbnail,row.thumbnail)
  }
  assert.equal(reads,2)
  for(let i=1;i<128;i++) cache.remember(String(i),[])
  assert.equal(cache.read('d').length,1)
  cache.remember('128',[])
  assert.equal(cache.read('1'),undefined)
  cache.remember('129',Array(20001).fill(row))
  assert.equal(cache.read('129'),undefined)
  assert.equal(cache.read('d').length,1)
})

test('scope changes and account replacement retire old search data, including cancelled and mismatched responses',async()=>{
  const cache=new DirectoryCache('aliyun'),calls=[]
  const scope={...folder('a:root'),space:true,spaceId:'a:root'}
  const row={...file('f','name.txt'),spaceId:'a:root'}
  const reader={list:async id=>{calls.push(id);return [row]}}
  const run=all=>new DirectorySearch('aliyun',reader,undefined,cache).start([scope],[row],'name','全部',undefined,all)
  await run(true)
  await run(true)
  await run(false)
  assert.deepEqual(calls,['a:root','a:root'])
  cache.clear()
  await assert.rejects(new DirectorySearch('aliyun',{list:async()=>[{...row,spaceId:'b:root'}]},undefined,cache)
    .start([scope],[row],'name','全部',undefined,true),/空间/)
  assert.equal(cache.read('a:root'),undefined)
  let release
  const job=new DirectorySearch('aliyun',{list:()=>new Promise(done=>{release=done})},undefined,cache)
  const pending=job.start([scope],[row],'name','全部',undefined,true)
  job.cancel()
  await assert.rejects(pending,/已停止/)
  release([row])
  await new Promise(done=>setImmediate(done))
  assert.equal(cache.read('a:root'),undefined)
  await run(true)
  store.version++
  await assert.rejects(run(true),/登录状态已变更/)
  assert.equal(cache.pages.size,0)
  assert.equal(calls.length,3)
})

function finderView(platform,rows,reader,path=[],session,recent=new DirectoryHistory()) {
  const finder=readFileSync(new URL('../entry/src/main/ets/cloud/DirectoryFinder.ets',import.meta.url),'utf8')
  const methods=['aboutToAppear','private stop','private filter','private showRows','private sortBy','private display','private async submit',
    'private readHistory','private showHistory','private saveHistory','private chooseHistory','private async changeHistory',
    'private async rememberTerm','private scope','private removeTerm','private useTerm',
    'private identified','private eligible','private restorable','private copyable','private locationBelowShortcuts','private splitSelection','private selectFor','private allowed',
    'private endSelection','private cancelAction','private begin','private toggle','private open','private apply','private showIssues','aboutToDisappear'].map(prefix=>{
    const start=finder.indexOf('  '+prefix+'(')
    assert.ok(start>=0,prefix)
    return finder.slice(start,finder.indexOf('\n  }',start)+4)
  })
  const Finder=new Function('DirectorySearch','DirectoryCache','matchesDirectory','ThumbnailSession','touchFeedback','directorySelection','restorableHit','copySelection','shareCopySelection','compareFiles','namePinyin',
    stripTypeScriptTypes('class Finder {\n'+methods.join('\n')+'\n}',{mode:'transform'})+
    '\nreturn Finder')(DirectorySearch,DirectoryCache,matchesDirectory,class {close(){}},()=>{},directorySelection,restorableHit,copySelection,shareCopySelection,compareFiles,undefined)
  const ui=Object.assign(new Finder(),{platform,rows,path,word:'name',type:'全部',everywhere:true,order:'名称',reverse:false,scroller:{scrollToIndex(){}},
    owner:reader,session,errors:[],actions:[],hits:[],recent,historyRound:0,onBackReady(back){this.back=back},
    data:{replace(hits){ui.hits=hits},getData(i){return ui.hits[i]},totalCount(){return ui.hits.length}},
    choose:name=>ui.actions.push(name),batch:name=>ui.actions.push(name),onError:err=>ui.errors.push(err),
    getUIContext:()=>({getFocusController:()=>({clearFocus(){}})})})
  ui.aboutToAppear()
  return ui
}

test('finder refresh replaces the viewport and descendants and closing releases the entire search cache',async()=>{
  const calls=[],items=[folder('d')]
  const ui=finderView('quark',items,{list:async id=>{calls.push(id);return id==='0'?items:[file('f','name.txt')]}})
  const cache=ui.cache
  await ui.submit()
  await ui.submit()
  assert.deepEqual(calls,['d'])
  await ui.submit(true)
  await ui.submit()
  assert.deepEqual(calls,['d','0','d'])
  assert.ok(cache.read('0'))
  ui.aboutToDisappear()
  assert.equal(cache.read('0'),undefined)
  assert.equal(cache.read('d'),undefined)
  assert.equal(ui.cache,undefined)
})

test('returning to the current directory after refresh cannot revive an uncacheable or expired entry',async t=>{
  t.mock.timers.enable({apis:['Date'],now:10000})
  for(const platform of ['pikpak','quark']){
    const calls=[]
    const row=name=>({...file('f',name+'name.txt'),contentRevision:platform==='pikpak'?'gcid':''})
    let live='new'
    const ui=finderView(platform,[row('old')],{async list(id){
      calls.push(id)
      return id==='0'?[row(live),folder('d')]:[file('nested','nested-name.txt')]
    }})
    const names=()=>ui.hits.map(hit=>hit.file.name)
    assert.deepEqual(names(),['oldname.txt'])
    await ui.submit(true)
    assert.deepEqual(names(),['nested-name.txt','newname.txt'])
    if(platform==='quark'){
      ui.filter(true)
      assert.deepEqual(names(),['newname.txt'])
      assert.deepEqual(calls,['0','d'])
      t.mock.timers.tick(45000)
    }else assert.equal(ui.cache.read('0'),undefined)
    live='latest'
    ui.filter(true)
    await new Promise(resolve=>setImmediate(resolve))
    assert.deepEqual(names(),['latestname.txt'])
    assert.deepEqual(calls,['0','d','0'])
    if(platform==='pikpak')assert.equal(ui.cache.read('0'),undefined)
    live='last'
    await ui.submit(true)
    ui.filter(true)
    await new Promise(resolve=>setImmediate(resolve))
    assert.deepEqual(names(),['lastname.txt'])
    assert.deepEqual(ui.errors,[])
    ui.aboutToDisappear()
  }
})

test('local-only fallback never reuses the initial subfolder on a late read, account change or failed refresh',async()=>{
  const calls=[],pending=[]
  const dir=folder('a')
  const ui=finderView('pikpak',[file('f','oldname.txt')],{async list(id){
    calls.push(id)
    if(id==='0'&&calls.length===1)return [dir]
    if(calls.length===2)return [{...file('f','newname.txt'),contentRevision:'gcid'}]
    return new Promise((resolve,reject)=>pending.push({resolve,reject}))
  }},[dir])
  const tick=()=>new Promise(resolve=>setImmediate(resolve))
  await ui.submit()
  assert.deepEqual(ui.hits.map(hit=>hit.file.name),['newname.txt'])
  ui.filter(true)
  assert.deepEqual(calls,['0','a','a'])
  ui.word='name.'
  ui.filter()
  assert.equal(ui.hits.length,0)
  assert.equal(calls.length,3)
  ui.filter(true)
  pending[1].resolve([file('f','latestname.txt')])
  await tick()
  pending[0].resolve([file('f','cancelledname.txt')])
  await tick()
  const selected=ui.hits[0]
  assert.equal(selected.file.name,'latestname.txt')
  const failed=ui.submit(true)
  pending[2].reject(Error('offline'))
  await failed
  assert.equal(ui.hits.length,0)
  assert.equal(ui.errors.length,1)
  ui.filter(true)
  store.version++
  pending[3].resolve([file('f','foreignname.txt')])
  await tick()
  ui.filter(true)
  ui.open('复制名称',selected)
  assert.deepEqual(ui.hits,[])
  assert.deepEqual(ui.actions,[])
  assert.deepEqual(calls,['0','a','a','a','0','a'])
  ui.aboutToDisappear()
})

test('an uncacheable share refresh uses its own reader and never stores or falls back to a previous grant',async()=>{
  const calls=[]
  let releases=0
  const dir=folder('a')
  const item=grant=>({...file('f','name.txt'),grant})
  const session={fork:()=>({async list(id){
    calls.push(id)
    return id===''?[dir]:[item('grant-'+calls.length)]
  },cancel(){releases++}})}
  const ui=finderView('quark',[item('old')],undefined,[dir],session)
  await ui.submit()
  assert.equal(ui.hits[0].file.grant,'grant-2')
  ui.filter(true)
  await new Promise(resolve=>setImmediate(resolve))
  assert.deepEqual(calls,['','a','a'])
  assert.equal(releases,2)
  assert.equal(ui.hits[0].file.grant,'grant-3')
  assert.equal(ui.cache.read('a'),undefined)
  ui.filter()
  assert.deepEqual(ui.hits,[])
  assert.equal(ui.refreshLocal,true)
  store.version++
  ui.filter(true)
  assert.equal(ui.refreshLocal,false)
  assert.equal(calls.length,3)
  ui.aboutToDisappear()
})

test('download and download-to forward the same eligible search rows and keep multi-directory selections scoped',async()=>{
  for(const action of ['下载','下载到…']){
    const a=folder('a'),b=folder('b')
    const denied={...file('blocked','name.txt'),downloadBlocked:true}
    const ui=finderView('quark',[a,b,denied],{list:async()=>[file('same','name.txt')]})
    ui.downloadable=true
    await ui.submit()
    const [blocked,first,second]=ui.hits
    const events=[]
    ui.choose=(name,path,row)=>events.push([name,path[0].id,row.id])
    ui.batch=(name,groups)=>events.push([name,groups.map(g=>[g.parent,g.files[0].id])])
    ui.open(action,blocked)
    ui.open(action,first)
    ui.begin()
    assert.deepEqual(ui.selectable,[1,2])
    ui.apply(action)
    ui.chosen=[1,2]
    ui.apply(action)
    second.file.downloadBlocked=true
    ui.apply(action)
    store.version++
    ui.chosen=[1]
    ui.apply(action)
    assert.deepEqual(events,[[action,'a','same'],[action,[['a','same'],['b','same']]]])
    ui.aboutToDisappear()
  }
})

test('category and name filters match upstream CloudSearchCategory and accept an explicit category without a keyword',async()=>{
  assert.deepEqual(directoryTypes,['全部','视频','文档','图片','音频','压缩包','文件夹','其他'])
  for(const [name,type] of [['Movie.MP4','视频'],['stream.ts','视频'],['Book.epub','文档'],['Sheet.XLSX','文档'],
    ['readme','文档'],['notes.txt.zip','文档'],['Project.tsx','文档'],['Avatar.avif','图片'],['Radio.opus','音频'],
    ['camera.HEIF','图片'],['photo.heic','图片'],['invoice.ofd','文档'],['clip.3gp','视频'],['album.ape','音频'],
    ['file.iso','压缩包'],['App.hap','其他'],['App.apk','其他']]) {
    assert.deepEqual(directoryTypes.filter(t=>matchesDirectory(file(name),'',t)),['全部',type])
  }
  assert.equal(matchesDirectory(folder('9','file.mp4'),' FILE ','文件夹'),true)
  assert.equal(matchesDirectory(folder('9','file.mp4'),'','视频'),false)
  const state=await new DirectorySearch('quark',query()).start([],[file('Movie.MP4')],'','视频')
  assert.equal(state.matches,1)
  assert.equal(state.groups[0].parent,'0')
  assert.equal(state.groups[0].relative,'当前目录')
})

test('empty or invalid searches do not read any folders',async()=>{
  const calls=[]
  const make=()=>new DirectorySearch('quark',{list:async p=>{calls.push(p);return []}})
  assert.equal((await make().start([],[folder('f')],'   ')).directories,0)
  await assert.rejects(make().start([],[folder('f')],'test','invalid'))
  await assert.rejects(make().start([],[folder('f')],'x'.repeat(121)))
  await assert.rejects(make().start([file('file')],[folder('f')],'test'))
  const traversal=await make().start([],[folder('dir/../sibling'),folder('..'),folder('invalid\n')],'dir')
  assert.equal(traversal.partial,true)
  assert.deepEqual(calls,[])
})

test('breadth-first search preserves real parent trails, identical IDs in different parents, metadata and visible progress',async()=>{
  const root=folder('sub','学习资料')
  const a=folder('a','练习'),b=folder('b','笔记'),c=folder('c','去年')
  const calls=[],updates=[]
  const tree={a:[root,b,c,file('same','Unit-1.txt'),file('same','Unit-1.txt')],
    b:[folder('0'),file('same','UNIT-2.txt')],c:[a,file('other','Unit-3.txt')]}
  const drive={list:async id=>{calls.push(id);return tree[id]}}
  const task=new DirectorySearch('baidu',drive)
  const current=[a,b,a,file('doc','unit-0.txt'),file('v','unit-1.mp4')]
  const state=await task.start([root],current,' unit ','文档',update=>updates.push(update))
  assert.deepEqual(calls,['a','b','c'])
  assert.equal(state.directories,4)
  assert.equal(state.matches,4)
  assert.equal(state.partial,false)
  assert.equal(updates[0].groups.length,1)
  assert.deepEqual(state.groups.map(g=>[g.parent,g.relative,g.files[0].name]),[
    ['sub','当前目录','unit-0.txt'],['a','练习','Unit-1.txt'],['b','笔记','UNIT-2.txt'],['c','练习 / 去年','Unit-3.txt']])
  assert.deepEqual(state.groups[3].path,[root,a,c])
  assert.equal(state.groups[3].files[0].thumbnail,'https://example.org/t')
  assert.equal(task.valid(),true)
  await assert.rejects(task.start([],[],'again'))
  store.version++
  assert.equal(task.valid(),false)
})

test('share scans only list through an independent fork, preserving the viewport session and its empty root ID',async()=>{
  let forks=0,cancels=0
  const share={fork(){forks++
    return {list:async id=>{assert.equal(id,'d'); return [file('f','name.txt')]},cancel:()=>{cancels++}}
  }}
  const task=new DirectorySearch('quark',undefined,share)
  const result=await task.start([],[file('h','name.txt'),folder('d')],'name')
  assert.equal(forks,1)
  assert.equal(cancels,1)
  assert.deepEqual(result.groups.map(g=>g.parent),['','d'])
})

test('stopping a late personal read never closes the page owner and does not publish or enqueue stale work',async()=>{
  let release
  const calls=[],updates=[]
  const task=new DirectorySearch('quark',{list:id=>{
    calls.push(id)
    return new Promise(resolve=>{release=resolve})
  }})
  const result=task.start([],[folder('d'),folder('more')],'name','全部',part=>updates.push(part))
  task.cancel()
  await assert.rejects(result,/已停止/)
  release([file('name.txt'),folder('late')])
  await new Promise(done=>setImmediate(done))
  assert.equal(task.valid(),false)
  assert.deepEqual(calls,['d'])
  assert.equal(updates.length,1)
  assert.equal(updates[0].matches,0)
})

test('late replies after account switches or login expiry never become results; share cancellation stops its own reader only',async()=>{
  const changed=new DirectorySearch('aliyun',{list:async()=>{store.version++;return [file('late')]}})
  await assert.rejects(changed.start([],[folder('d')],'late'),/登录状态已变更/)
  assert.equal(changed.valid(),false)
  const expired=new DirectorySearch('quark',{list:async()=>{throw Error('登录已过期，请重新登录')}})
  await assert.rejects(expired.start([],[folder('d')],'a'),/登录已过期/)
  assert.equal(expired.valid(),false)
  let cancel=0
  const share={fork:()=>({list:()=>new Promise(()=>{}),cancel:()=>{cancel++}})}
  const task=new DirectorySearch('xunlei',undefined,share)
  const ready=task.start([],[folder('d')],'name')
  task.cancel()
  await assert.rejects(ready,/已停止/)
  assert.equal(cancel,1)
})

test('partial reads keep successful parents and stop on consecutive failures or limits',async()=>{
  let calls=0
  const task=new DirectorySearch('quark',{list:async id=>{
    calls++
    if(id==='one') return [file('match')]
    throw Error('not readable')
  }})
  const result=await task.start([],[folder('zero'),folder('one'),...Array.from({length:10},(_,i)=>folder('d'+i))],'match')
  assert.equal(calls,7)
  assert.equal(result.matches,1)
  assert.equal(result.skipped,6)
  assert.equal(result.issues.length,6)
  assert.match(result.issues.at(-1).reason,/连续 5/)
  assert.equal(result.partial,true)
  const limited=await new DirectorySearch('quark',query()).start([],Array.from({length:5010},(_,i)=>file('f'+i)),'f')
  assert.equal(limited.matches,5000)
  assert.equal(limited.issueCount,1)
  assert.match(limited.issues[0].reason,/5000/)
  assert.equal(limited.partial,true)
  const deep=new DirectorySearch('quark',{list:async p=>[folder(String(Number(p)+1))]})
  const nested=await deep.start([],[folder('1')],'no')
  assert.equal(nested.directories,65)
  assert.equal(nested.partial,true)
})

test('history is opt-in, scoped to the page and active identity, bounded, privately cleared and case-insensitive',()=>{
  const a=new DirectoryHistory(),b=new DirectoryHistory()
  a.add('default-off')
  assert.deepEqual(a.list(),[])
  a.bind(store.watching('quark'))
  a.setEnabled(true)
  a.add(' PDF ')
  a.add('notes')
  a.add('pdf')
  assert.deepEqual(a.list(),['pdf','notes'])
  assert.deepEqual(b.list(),[])
  a.remove('NOTES')
  assert.deepEqual(a.list(),['pdf'])
  for(let i=0;i<16;i++) a.add('test'+i)
  assert.equal(a.list().length,12)
  assert.equal(a.list()[0],'test15')
  store.version++
  a.add('new-account')
  assert.deepEqual(a.list(),[])
  a.bind(store.watching('quark'))
  a.add('unit')
  a.clear()
  assert.deepEqual(a.list(),[])
  a.add('unit')
  a.setEnabled(false)
  a.setEnabled(true)
  assert.deepEqual(a.list(),[])
})

test('a finder may reuse terms within a drive, never across an album, family, account, share or workspace',()=>{
  const open=(history,platform,drive,space)=>history.forScope(platform,drive,space,store.watching(platform))
  let history=new DirectoryHistory()
  for(const [platform,drive,space] of [
    ['aliyun',true,'a:root'],['aliyun',true,'b:root'],['aliyun',true,''],['aliyun',false,''],
    ['c139',true,'0'],['c139',true,'@c139:a'],['wopan',true,'@wopan:a'],
    ['tianyi',true,'@tianyi:a'],['ctfile',true,'@ctfile:1'],['ctfile',true,'@ctfile:2']
  ]){
    const old=history
    history=open(old,platform,drive,space)
    assert.notEqual(history,old)
    assert.equal(history.isEnabled(),false)
    history.add('disabled')
    assert.deepEqual(history.list(),[])
    history.setEnabled(true)
    history.add('first')
    history.add('Second')
    assert.equal(open(history,platform,drive,space),history)
    old.setEnabled(true)
    old.add('late')
    old.remove('first')
    assert.deepEqual(old.list(),[])
    assert.deepEqual(history.list(),['Second','first'])
  }
  const stale=history
  store.version++
  assert.equal(stale.isEnabled(),false)
  assert.deepEqual(stale.list(),[])
  history=open(stale,'ctfile',true,'@ctfile:2')
  assert.notEqual(history,stale)
  assert.equal(history.isEnabled(),false)
  history.setEnabled(true)
  history.add('new')
  history.bind(store.watching('ctfile'))
  assert.equal(history.isEnabled(),false)
  assert.deepEqual(history.list(),[])
})

test('the search chip removes one term without re-running it, and obsolete chips cannot run after deletion or sign-out',()=>{
  const finder=readFileSync(new URL('../entry/src/main/ets/cloud/DirectoryFinder.ets',import.meta.url),'utf8')
  const methods=['useTerm','removeTerm','showHistory','saveHistory'].map(name=>{
    const start=finder.indexOf('  private '+name+'(')
    assert.ok(start>=0,name)
    return finder.slice(start,finder.indexOf('\n  }',start)+4)
  })
  const Finder=new Function(stripTypeScriptTypes('class Finder {\n'+methods.join('\n')+'\n}',{mode:'transform'})+'\nreturn Finder')()
  const recent=new DirectoryHistory()
  recent.bind(store.watching('quark'))
  recent.setEnabled(true)
  recent.add('first')
  recent.add('second')
  const calls=[]
  const ui=Object.assign(new Finder(),{recent,terms:recent.list(),remember:true,filter(){},submit(){calls.push(this.word)}})
  ui.removeTerm('second')
  ui.useTerm('second')
  assert.deepEqual(ui.terms,['first'])
  assert.deepEqual(calls,[])
  ui.useTerm('first')
  assert.deepEqual(calls,['first'])
  store.version++
  ui.useTerm('first')
  assert.deepEqual(ui.terms,[])
  assert.deepEqual(calls,['first'])
})

test('opening search after a breadcrumb return, favorite jump or workspace switch derives fresh privacy context',()=>{
  const page=readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets',import.meta.url),'utf8')
  const methods=['startSearch','spaceId'].map(name=>{
    const start=page.indexOf('  private '+name+'(')
    assert.ok(start>=0,name)
    return page.slice(start,page.indexOf('\n  }',start)+4)
  })
  const Panel=new Function('AccountStore','Curve',
    stripTypeScriptTypes('class Panel {\n'+methods.join('\n')+'\n}',{mode:'transform'})+'\nreturn Panel')(store,{})
  const ui=Object.assign(new Panel(),{terms:new DirectoryHistory(),drive:true,stack:[],items:[],link:{platform:'aliyun'},
    setDirection(){},getUIContext:()=>({animateTo:(_options,fn)=>fn()}),listingCurrent:store.watching('aliyun')})
  ui.stack=[{space:true,spaceId:'a:root'}]
  ui.startSearch()
  ui.terms.setEnabled(true)
  ui.terms.add('private')
  const first=ui.terms
  ui.stack.push({spaceId:'a:root'})
  ui.startSearch()
  assert.deepEqual(ui.terms.list(),['private'])
  ui.stack=[{space:true,spaceId:'b:root'}]
  ui.startSearch()
  assert.equal(ui.terms.isEnabled(),false)
  assert.deepEqual(first.list(),[])
  ui.terms.setEnabled(true)
  ui.terms.add('second')
  ui.stack=[]
  ui.items=[{space:true,spaceId:'a:root'},{space:true,spaceId:'b:root'}]
  ui.startSearch()
  assert.deepEqual(ui.terms.list(),[])
  ui.link.platform='ctfile'
  ui.items=[]
  let workspace='1'
  ui.account={readWorkspace:()=>workspace}
  ui.startSearch()
  ui.terms.setEnabled(true)
  ui.terms.add('scope')
  workspace='2'
  ui.startSearch()
  assert.equal(ui.terms.isEnabled(),false)
  assert.deepEqual(ui.terms.list(),[])
})

test('drive history requires opt-in for each space and root and never promotes one-session terms',async()=>{
  const db=new Map(),keys=[],writes=[]
  const bind=(space='0',personal=true)=>new DirectoryHistory().forScope('quark',personal,space,store.watching('quark'),key=>{
    keys.push(key)
    return {valid:store.watching('quark'),records:async next=>{
      if(next!==undefined) {
        writes.push(next)
        if(next) db.set(key,next)
        else db.delete(key)
      }
      return db.get(key)??''
    }}
  })
  const ui=finderView('quark',[],query(),[],undefined,bind())
  await ui.historyPending
  assert.equal(ui.historyMode,'关闭')
  assert.equal(ui.allowLocal,true)
  await ui.rememberTerm('not retained')
  ui.chooseHistory('仅本次')
  await ui.historyPending
  await ui.rememberTerm('only this time')
  assert.deepEqual(ui.terms,['only this time'])
  assert.equal(writes.length,0)
  ui.chooseHistory('保存在本机')
  await ui.historyPending
  assert.deepEqual(writes,['[]'])
  for(let i=0;i<15;i++) await ui.rememberTerm('Item'+i)
  await ui.rememberTerm(' item10 ')
  ui.aboutToDisappear()
  const child=[folder('a')]
  const reopened=finderView('quark',[],query(),child,undefined,bind())
  await reopened.historyPending
  assert.equal(reopened.historyMode,'保存在本机')
  assert.equal(reopened.terms.length,12)
  assert.deepEqual(reopened.terms.slice(0,2),['item10','Item14'])
  assert.equal(reopened.terms.includes('Item10'),false)
  reopened.removeTerm('Item12')
  assert.equal(JSON.parse(db.get(keys[0])).length,11)
  reopened.word=''
  reopened.scope(false)
  await reopened.historyPending
  assert.equal(reopened.historyMode,'关闭')
  assert.deepEqual(reopened.terms,[])
  reopened.chooseHistory('保存在本机')
  await reopened.historyPending
  await reopened.rememberTerm('folder')
  assert.equal(db.size,2)
  const nested=bind()
  await nested.open([folder('another'),folder('a')],false)
  assert.deepEqual(nested.list(),[])
  reopened.scope(true)
  await reopened.historyPending
  assert.equal(reopened.terms.length,11)
  reopened.removeTerm()
  assert.equal(db.get(keys[0]),'[]')
  reopened.chooseHistory('关闭')
  await reopened.historyPending
  assert.equal(db.has(keys[0]),false)
  reopened.scope(false)
  await reopened.historyPending
  assert.deepEqual(reopened.terms,['folder'])
  reopened.chooseHistory('仅本次')
  await reopened.historyPending
  assert.equal(db.size,0)
  const album=bind('album:root')
  const root={...folder('album:root'),space:true,spaceId:'album:root'}
  await album.open([root],true)
  await album.choose('保存在本机')
  album.add('albums')
  await album.save()
  const other=bind('drive:root')
  await other.open([],true)
  assert.deepEqual(other.list(),[])
  await other.open([root],true)
  assert.equal(other.canSave(),false)
  const before=keys.length
  const share=bind('0',false)
  await share.open([],true)
  await share.choose('保存在本机')
  assert.equal(share.mode(),'关闭')
  assert.equal(keys.length,before)
  assert.ok(writes.every(value=>!value.includes('only this time')&&!value.includes('not retained')))
})

test('a rapid return during opt-in reloads the explicit choice and a failed opt-out suspends recording',async()=>{
  const writes=[]
  let value='',complete
  const root=new DirectoryHistory().forScope('quark',true,'0',store.watching('quark'),()=>({
    valid:store.watching('quark'),records:async next=>{
      if(next===undefined) return value
      if(next==='') throw Error('unavailable')
      writes.push(next)
      value=next
      if(writes.length===1)await new Promise(done=>complete=done)
      return value
    }
  }))
  await root.open([],true)
  await root.choose('仅本次')
  root.add('session')
  const changing=root.choose('保存在本机')
  await root.open([],true)
  assert.equal(root.mode(),'保存在本机')
  complete()
  await changing
  assert.deepEqual(root.list(),[])
  root.add('saved')
  await root.save()
  await assert.rejects(root.choose('关闭'))
  assert.equal(root.isEnabled(),false)
  root.add('after')
  await root.save()
  assert.deepEqual(writes,['[]','["saved"]'])
})

test('late search history reads cannot repopulate another root, write to it or follow a switched account',async()=>{
  const pending=[],writes=[]
  const scope=new DirectoryHistory().forScope('quark',true,'0',store.watching('quark'),()=>({
    valid:store.watching('quark'), records:next=>next===undefined?new Promise(done=>pending.push(done)):writes.push(next)
  }))
  const ui=finderView('quark',[],query(),[folder('a')],undefined,scope)
  const first=ui.rememberTerm('first')
  ui.word=''
  ui.scope(false)
  pending[1]('["folder"]')
  await ui.historyPending
  pending[0]('["wrong"]')
  await first
  assert.deepEqual(ui.terms,['folder'])
  assert.deepEqual(writes,[])
  ui.scope(true)
  const last=ui.rememberTerm('late')
  store.version++
  pending[2]('["wrong"]')
  await last
  assert.deepEqual(ui.terms,[])
  assert.deepEqual(writes,[])
})

test('a file and a folder with the same numeric ID are independent in either order', async () => {
  const rows = [file('42','demo.txt'), folder('42','sub')]
  const child = {...file('43','demo-child.txt'),listedParent:'42',listedVersion:'a'.repeat(64)}
  for (const root of [rows, rows.slice().reverse()]) {
    const calls=[],cache=new DirectoryCache('pan123')
    const drive = {forkReader:()=>({
      list:async id=>{calls.push(id);return [{...child}]},close:()=>calls.push('closed')
    })}
    const run=word=>new DirectorySearch('pan123',drive,undefined,cache).start([],root,word)
    const state = await run('demo')
    assert.equal(state.partial, false)
    assert.deepEqual(state.groups.map(group => group.files[0].name), ['demo.txt','demo-child.txt'])
    state.groups[1].files[0].listedParent='other'
    const group=(await run('child')).groups[0]
    const cached=group.files[0]
    assert.equal(cached.listedParent,'42')
    assert.equal(cached.listedVersion,child.listedVersion)
    assert.equal(cached.thumbnail,undefined)
    assert.deepEqual(calls,['42','closed','closed'])
    const verify=entry=>refreshSearchGroup('pan123',group,true,async id=>id==='0'?rows:[entry],()=>true)
    assert.deepEqual((await verify(child)).files,[child])
    await assert.rejects(verify({...child,listedVersion:'b'.repeat(64)}),/已变化/)
    for(const change of [{listedParent:'5'},{listedVersion:child.thumbnail},{listedVersion:undefined}]){
      cache.remember('42',[{...child,...change}])
      assert.equal(cache.read('42'),undefined)
    }
  }
})

test('the Weiyun result keeps its issuing parent after the search reader closes',async()=>{
  const entry={...file('n','name.txt'),listedParent:'p'}
  const cache=new DirectoryCache('weiyun')
  const owner={forkReader:()=>({list:async()=>[entry],close(){}})}
  const result=await new DirectorySearch('weiyun',owner,undefined,cache).start([],[folder('p')],'name')
  assert.equal(result.groups[0].files[0].listedParent,'p')
  assert.equal(cache.read('p'),undefined)
  await assert.rejects(refreshSearchGroup('weiyun',result.groups[0],true,
    async id=>id==='0'?[folder('p')]:[{...entry,listedParent:'other'}],()=>true),/已变化/)
})

test('searching all files from a subfolder visits sibling paths and uses the correct personal/share root',async()=>{
  for(const drive of [true,false]){
    const calls=[]
    const root=drive?'0':''
    const a=folder('a','same'),b=folder('b','same')
    const reader={list:async parent=>{
      calls.push(parent)
      if(parent===root)return [a,b]
      return [file(parent,'same.jpg')]
    },cancel(){}}
    const job=new DirectorySearch('quark',drive?reader:undefined,drive?undefined:{fork:()=>reader})
    const result=await job.start([a],[file('stale','old.jpg')],'','图片',undefined,true)
    assert.deepEqual(calls,[root,'a','b'])
    assert.deepEqual(result.groups.map(g=>[g.path[0].id,g.files[0].id]),[['a','a'],['b','b']])
    assert.equal(result.partial,false)
  }
})

test('all-file search stays inside the chosen Aliyun drive or family root and retains it in every result path',async()=>{
  for(const platform of ['aliyun','tianyi','c139']){
    const id=platform==='aliyun'?'a:root':'@'+platform+':a'
    const scope={...folder(id),spaceId:id,space:true,readOnly:platform!=='aliyun'}
    const child={...folder('b'),spaceId:id}
    const first={...file('c','same.jpg'),spaceId:id}
    const second={...file('d','same.jpg'),spaceId:id}
    for(const path of [[scope],[scope,child]]){
      const calls=[]
      const reader={async list(parent){
        calls.push(parent)
        if(parent===id)return [child,first]
        if(parent===child.id)return [second]
        return []
      }}
      const result=await new DirectorySearch(platform,reader).start(path,[],'','图片',undefined,true)
      assert.deepEqual(calls,[id,child.id],platform)
      assert.deepEqual(result.groups.map(group=>[group.parent,group.path.map(f=>f.id)]),[[id,[id]],[child.id,[id,child.id]]])
      assert.deepEqual(result.groups.map(group=>group.files[0]),[first,second])
    }
    const local=await new DirectorySearch(platform,query()).start([scope,child],[second],'','图片')
    assert.deepEqual(local.groups[0].path,[scope,child])
  }
})

test('Wopan reissues scoped directory keys on its own reader and never traverses a sibling space',async()=>{
  const {Wopan}=loadDrive(['drives/Wopan.ets'],['Wopan'],{
    woHash,woEnvelope:async raw=>raw,woHeader:async key=>({key})
  })
  const reply=DATA=>({STATUS:'200',RSP:{RSP_CODE:'0000',DATA}})
  const spaces=()=>reply({defaultHomeId:'home',defaultHomeName:'家庭'})
  const root=()=>reply({files:[{id:'parent',type:'0',name:'资料'}]})
  const current=()=>reply({files:[{id:'42',fid:'data-id',type:'1',fileName:'same.jpg',size:37}]})
  const browser=driveFixture(Wopan,'wopan',[spaces(),root()])
  const [personal,home]=await browser.drive.list('@spaces')
  const [child]=await browser.drive.list(home.id)
  for(const mode of ['all','subtree','local','personal']){
    const family=mode!=='personal'
    const isolated=driveFixture(Wopan,'wopan',family?[spaces(),root(),current()]:[spaces(),current()])
    const owner={list:id=>browser.drive.list(id),forkReader:()=>isolated.drive}
    const path=family?[home,child]:[personal]
    const result=await new DirectorySearch('wopan',owner).start(path,[],'same','全部',undefined,
      mode==='all'||!family,mode==='local')
    assert.equal(result.partial,false)
    assert.equal(result.matches,1)
    assert.deepEqual(result.groups[0].path.map(dir=>dir.id),path.map(dir=>dir.id))
    const hit=result.groups[0].files[0]
    assert.equal(hit.spaceId,path[0].id)
    assert.equal(!!hit.readOnly,family)
    assert.equal(isolated.calls[0].payload.header.key,'FamilyUserCurrentEncode')
    const args=isolated.calls.slice(1).map(call=>JSON.parse(call.payload.body.param))
    assert.deepEqual(args.map(p=>[p.spaceType,p.familyId,p.parentDirectoryId]),
      family?[['1','home','0'],['1','home','parent']]:[['0',undefined,'0']])
    assert.equal(isolated.drive.closed,true)
  }
  assert.equal(browser.calls.length,2)
  assert.equal(browser.drive.closed,false)
})

test('an unverified Wopan breadcrumb cannot fall back to a personal or unrestricted directory',async()=>{
  const id='@wopan:home'
  const space={...folder(id),space:true,spaceId:id,readOnly:true}
  const dir={...folder(id+':d:1'),spaceId:id,readOnly:true}
  for(const patch of [{name:'other'},{spaceId:'0'},{readOnly:false},{downloadBlocked:true},{folder:false}]){
    const calls=[]
    const owner={forkReader:()=>({async list(parent){
      calls.push(parent)
      return parent==='@spaces'?[space]:[{...dir,...patch}]
    },close(){calls.push('closed')}})}
    await assert.rejects(new DirectorySearch('wopan',owner).start([space,dir],[],'name'),/空间|变化/)
    assert.deepEqual(calls,['@spaces',id,'closed'])
  }
  const owner={forkReader:()=>({async list(parent){assert.equal(parent,'@spaces');return []},close(){}})}
  for(const path of [[space,dir],[dir]]){
    await assert.rejects(new DirectorySearch('wopan',owner).start(path,[],'name','全部',undefined,true),/空间|变化/)
  }
})

test('discarding a Wopan space check releases its fork before a late grant can trigger another read',async()=>{
  const id='@wopan:home'
  const space={...folder(id),space:true,spaceId:id,readOnly:true}
  for(const cancel of [true,false]){
    let release
    const calls=[]
    const owner={forkReader:()=>({list(parent){
      calls.push(parent)
      return new Promise(resolve=>{release=resolve})
    },close(){calls.push('closed')}})}
    const task=new DirectorySearch('wopan',owner)
    const pending=task.start([space],[],'name')
    if(cancel) task.cancel()
    else store.version++
    release([space])
    await assert.rejects(pending,cancel?/停止/:/登录状态已变/)
    assert.deepEqual(calls,['@spaces','closed'])
  }
})

test('a changed workspace cannot redirect search to a personal or sibling drive',async()=>{
  const scope={...folder('a:root'),space:true,spaceId:'a:root'}
  const job=()=>new DirectorySearch('aliyun',{list:async()=>[{...file('c','same.jpg'),spaceId:'b:root'}]})
  await assert.rejects(job().start([scope],[],'same','全部',undefined,true),/空间/)
  await assert.rejects(job().start([{...scope,spaceId:'b:root'}],[],'same','全部',undefined,true),/空间/)
})

test('search selection preserves same-named files in different directories and removes children of selected folders',()=>{
  const a=folder('a','same'),b=folder('b','same'),sub=folder('sub')
  const hit=(path,file)=>({path,file,location:'ignored'})
  const hits=[hit([a,sub],file('c')),hit([b],file('x','same.pdf')),hit([a],file('x','same.pdf')),
    hit([a],sub),hit([a],file('x','same.pdf')),hit([a],file('sub','same.bin'))]
  const grouped=directorySelection(hits)
  assert.deepEqual(grouped.map(g=>[g.parent,g.files.map(f=>(f.folder?'folder:':'file:')+f.id)]),
    [['b',['file:x']],['a',['file:x','folder:sub','file:sub']]])
  assert.deepEqual(directorySelection(hits.concat(hit([],a))).map(g=>g.files.map(f=>f.id)),[['x'],['a']])
  assert.deepEqual(directorySelection([hit([a],file('a','same-id'))])[0].files[0].name,'same-id')
  assert.throws(()=>directorySelection([hit([a,a],file('x'))]))
  assert.throws(()=>directorySelection([hit([],file('x','a')),hit([],file('x','b'))]))
})

test('blocked subtrees are skipped and a rate limit stops traversal immediately',async()=>{
  const read=[]
  const task=new DirectorySearch('quark',{list:async id=>{read.push(id);throw Error('服务限流，请稍后重试')}})
  const state=await task.start([],[{...folder('private'),downloadBlocked:true},folder('first'),folder('other')],'search')
  assert.deepEqual(read,['first'])
  assert.equal(state.partial,true)
  assert.equal(state.skipped,2)
})

test('cancelled and failed traversals never touch the active parent or download mappings',async()=>{
  for(const platform of ['weiyun','pan123','wopan']){
    for(const cancel of [true,false]){
      let finish,closed=0,used=0
      const owner={list(){used++;throw Error('shared browser read')},forkReader:()=>({
        list:()=>cancel?new Promise(resolve=>{finish=resolve}):Promise.reject(Error('network')),close(){closed++}
      })}
      const task=new DirectorySearch(platform,owner)
      const read=task.start([],[folder('p')],'q')
      if(cancel) {
        task.cancel()
        await assert.rejects(read,/停止/)
        finish([])
      } else assert.equal((await read).partial,true)
      assert.equal(used,0,platform)
      assert.equal(closed,1,platform)
    }
  }
})

test('a failed root refresh cannot pass off the current folder as a global search',async()=>{
  const job=new DirectorySearch('baidu',{list:async()=>{throw new Error('目录读取失败')}})
  await assert.rejects(job.start([folder('d')],[file('x')],'x','全部',undefined,true),/目录读取失败/)
})

test('searching a partial Lanzou directory reads the entire list in an isolated session',async()=>{
  const cache=new DirectoryCache('lanzou',false)
  const initial=[file('a','first.txt')]
  const calls=[]
  const reader={fork(){return {async list(id){calls.push(id);return [...initial,file('b','second.txt')]},cancel(){}}}}
  cache.retireViewport()
  const result=await new DirectorySearch('lanzou',undefined,reader,cache).start([],initial,'second')
  assert.deepEqual(calls,[''])
  assert.equal(result.matches,1)
  assert.equal(result.groups[0].files[0].id,'b')
  assert.equal(initial.length,1)
})

test('share search can save a no-download selection while protecting blocked ancestors and read-only spaces',()=>{
  const entry={...file('a','name.txt'),downloadBlocked:true}
  const ui=finderView('quark',[entry],undefined,[],{})
  ui.canRestore=true
  ui.begin(0)
  assert.equal(ui.picking,true)
  ui.apply('下载')
  ui.apply('复制到')
  assert.deepEqual(ui.actions,[])
  ui.apply('转存')
  assert.deepEqual(ui.actions,['转存'])
  ui.endSelection()
  for(const blocked of [{restoreBlocked:true},{readOnly:true},{space:true}]) {
    ui.open('转存',{file:entry,path:[{...folder('d'),...blocked}]})
    ui.open('转存',{file:{...entry,...blocked},path:[]})
  }
  ui.canRestore=false
  ui.open('转存',ui.hits[0])
  assert.deepEqual(ui.actions,['转存'])
})

test('the search stop action cancels only the pending download and ignores stale commands until it settles',()=>{
  for(const multi of [true,false]){
    const ui=finderView('quark',[file('a','name-a'),file('b','name-b')],{})
    ui.downloadable=true
    ui.picking=false
    ui.chosen=[]
    const hits=ui.hits
    ui.close=()=>ui.actions.push('close')
    ui.stopAdding=()=>ui.actions.push('stop')
    if(multi)ui.begin(0)
    ui.adding=true
    ui.selectFor('全选')
    ui.toggle(1,hits[1])
    ui.apply('下载')
    ui.apply('转存')
    ui.apply('复制到')
    ui.begin(1)
    ui.open('下载',hits[1])
    ui.cancelAction()
    assert.deepEqual(ui.actions,['stop'])
    assert.equal(ui.errors.length,0)
    assert.equal(ui.hits,hits)
    assert.equal(ui.word,'name')
    assert.deepEqual(ui.chosen,multi?[0]:[])
    ui.adding=false
    ui.cancelAction()
    assert.equal(ui.picking,false)
    assert.deepEqual(ui.actions,multi?['stop']:['stop','close'])
  }
})

test('stopping an active search leaves existing hits and ignores its late result',async()=>{
  for(const back of [false,true]){
    let reply
    const ui=finderView('quark',[folder('d')],{list:()=>new Promise(resolve=>{reply=resolve})})
    ui.close=()=>ui.actions.push('close')
    const search=ui.submit()
    await new Promise(resolve=>setImmediate(resolve))
    assert.ok(ui.running)
    const hits=ui.hits
    if(back)assert.equal(ui.back(),true)
    else ui.cancelAction()
    assert.equal(ui.running,false)
    assert.equal(ui.back(),false)
    assert.deepEqual(ui.actions,[])
    reply([file('r','late-name.txt')])
    await search
    assert.deepEqual(ui.actions,[])
    assert.deepEqual(ui.errors,[])
    assert.equal(ui.hits,hits)
  }
})

test('accepted search downloads clear just the submitted selection without losing the query or results',()=>{
  for(const action of ['下载','下载到…']){
    for(const outcome of ['accepted','replaced','closed']){
      const ui=finderView('quark',[file('a','name-a'),file('b','name-b')],{})
      ui.downloadable=true
      let accept
      const hits=ui.hits
      ui.batch=(name,groups,done)=>{
        assert.equal(name,action)
        assert.deepEqual(groups[0].files,[hits[0].file])
        accept=done
      }
      ui.begin(0)
      ui.apply(action)
      assert.deepEqual(ui.chosen,[0])
      if(outcome==='replaced') {ui.endSelection();ui.begin(1)}
      if(outcome==='closed')ui.aboutToDisappear()
      accept()
      if(outcome==='accepted'){
        assert.equal(ui.picking,false)
        assert.deepEqual(ui.chosen,[])
        assert.equal(ui.word,'name')
        assert.equal(ui.hits,hits)
      }else if(outcome==='replaced'){
        assert.equal(ui.picking,true)
        assert.deepEqual(ui.chosen,[1])
      }
    }
  }
})

test('mixed search permissions offer explicit download, save and copy sets and never silently shrink a batch',()=>{
  const rows=[{...file('d','name-d.txt'),restoreBlocked:true},
    {...file('r','name-r.txt'),downloadBlocked:true},file('c','name-c.txt'),file('m','name-m.m3u8')]
  const ui=finderView('quark',rows,undefined,[],{})
  ui.canRestore=ui.canCopy=ui.downloadable=true
  ui.batch=(action,groups)=>ui.actions.push([action,groups.flatMap(group=>group.files.map(item=>item.id))])
  ui.begin()
  assert.equal(ui.splitSelection(),true)
  assert.deepEqual(ui.hits.map(hit=>hit.file.id),['c','d','m','r'])
  // Only c can download, restore and copy. All remaining rows have a
  // free shortcut for Locate, including rows that cannot be downloaded.
  assert.deepEqual(ui.hits.map(hit=>ui.locationBelowShortcuts(hit)),[true,false,false,false])
  ui.chosen=[1,3]
  ui.begin(2)
  assert.deepEqual(ui.chosen,[1,3])
  for (const action of ['下载','下载到…','复制到','转存']) ui.apply(action)
  assert.deepEqual(ui.actions,[])
  assert.deepEqual(ui.chosen,[1,3])
  assert.equal(ui.errors.length,4)
  ui.selectFor('下载')
  assert.deepEqual(ui.chosen,[0,1,2])
  ui.apply('下载到…')
  ui.selectFor('转存')
  assert.deepEqual(ui.chosen,[0,2,3])
  ui.apply('转存')
  ui.selectFor('复制到')
  assert.deepEqual(ui.chosen,[0])
  ui.apply('复制到')
  rows[2].restoreBlocked=true
  ui.apply('复制到')
  assert.deepEqual(ui.chosen,[0])
  assert.deepEqual(ui.actions,[['下载到…',['c','d','m']],['转存',['c','m','r']],['复制到',['c']]])
  ui.selectFor('清空')
  assert.deepEqual(ui.chosen,[])
  ui.endSelection()
  ui.selectFor('下载')
  assert.deepEqual(ui.chosen,[])
})

test('uniform permissions preserve one-click select all and only explicit copy candidates can be sent',()=>{
  const ui=finderView('quark',[file('a','name-a.txt'),file('b','name-b.txt')],query())
  ui.canCopy=ui.downloadable=true
  ui.begin()
  assert.equal(ui.splitSelection(),false)
  ui.selectFor('全选')
  assert.deepEqual(ui.chosen,[0,1])
  ui.selectFor('全选')
  assert.deepEqual(ui.chosen,[])
  ui.endSelection()
  ui.hits[1].file.bytes=0
  ui.begin(1)
  assert.equal(ui.splitSelection(),true)
  ui.apply('复制到')
  ui.apply('下载')
  assert.deepEqual(ui.actions,['下载'])
  ui.selectFor('复制到')
  assert.deepEqual(ui.chosen,[0])
  ui.apply('复制到')
  assert.deepEqual(ui.actions,['下载','复制到'])
  store.version++
  ui.selectFor('下载')
  assert.deepEqual(ui.chosen,[0])
  ui.apply('下载')
  assert.match(ui.errors.at(-1).message,/账号已变更/)
  assert.deepEqual(ui.actions,['下载','复制到'])
})

test('share save forwards distinct directory groups to the owner and respects restrictions on ancestors',()=>{
  const ui=finderView('quark',[file('a','name-a.txt'),file('b','name-b.txt')],undefined,[],{})
  ui.canRestore=ui.canCopy=ui.downloadable=true
  ui.hits[0].path=[{...folder('one'),downloadBlocked:true}]
  ui.hits[1].path=[folder('two')]
  ui.batch=(name,groups)=>ui.actions.push([name,groups.map(group=>group.parent)])
  ui.open('下载',ui.hits[0])
  ui.open('复制到',ui.hits[0])
  ui.begin()
  ui.selectFor('转存')
  ui.apply('转存')
  assert.deepEqual(ui.chosen,[0,1])
  assert.deepEqual(ui.actions,[['转存',['one','two']]])
  ui.hits[1].path[0].restoreBlocked=true
  ui.apply('转存')
  ui.selectFor('复制到')
  ui.apply('复制到')
  assert.deepEqual(ui.actions,[['转存',['one','two']]])
})

test('personal search menus recheck live access before acting, while share results never dispatch management', () => {
  for (const personal of [false,true]) {
    const entry = file('a','name.txt')
    const ui = finderView('quark',[entry],personal?{list:async()=>[]}:undefined,[],personal?undefined:{})
    const hit = {path:[],file:entry}
    ui.manageAction=()=>false
    ui.open('删除',hit)
    assert.deepEqual(ui.actions,[])
    ui.manageAction=(name,path,row)=>name==='重命名' && path===hit.path && row===entry
    ui.open('重命名',hit)
    assert.deepEqual(ui.actions,personal?['重命名']:[])
    ui.aboutToDisappear()
  }
})

test('one or two issue cards fit their content, longer lists expand and back preserves the search',async()=>{
  for (const count of [1,2,3]) {
    const blocked=Array.from({length:count},(_,i)=>({...folder(String(i+1)),downloadBlocked:true}))
    const ui=finderView('quark',blocked,{async list(){throw Error('blocked')}})
    await ui.submit()
    ui.showIssues()
    assert.equal(ui.issuesOpen,true)
    assert.equal(ui.compactIssues,count<=2)
    assert.equal(ui.back(),true)
    assert.equal(ui.issuesOpen,false)
    assert.equal(ui.issues.length,count)
    ui.aboutToDisappear()
    ui.showIssues()
    assert.equal(ui.issuesOpen,false)
  }
})

test('search reports bounded relative issues without copying links or provider error bodies, refresh replaces them',async()=>{
  const skipped=Array.from({length:32},(_,i)=>({...folder(String(i+1)),downloadBlocked:true}))
  const bad={...folder('other'),name:'https://invalid.test/private?token=secret'}
  const initial=[bad,...skipped]
  const ui=finderView('quark',initial,{async list(id){
    if(id==='0')return [file('ok','name.txt')]
    throw Error('权限受限 token=secret')
  }})
  await ui.submit()
  assert.equal(ui.issueCount,33)
  assert.equal(ui.issues.length,30)
  assert.doesNotMatch(JSON.stringify(ui.issues),/secret|https:|private/)
  await ui.submit(true)
  assert.equal(ui.issueCount,0)
  assert.deepEqual(ui.issues,[])
  const issue=await new DirectorySearch('quark',{async list(){throw Error('权限受限 token=secret')}}).start([],[bad],'name')
  assert.deepEqual(issue.issues,[{location:'文件夹',reason:'无权访问此目录'}])
  ui.aboutToDisappear()
})

test('reordering hits keeps equal IDs tied to their original folders and freezes the order during selection',async()=>{
  const a=folder('a'),b=folder('b')
  const reader={async list(id){return [{...file('same','name'+(id==='a'?10:2)+'.txt'),bytes:id==='a'?23:5,modified:id==='a'?7:9}]}}
  const ui=finderView('quark',[a,b],reader)
  ui.downloadable=true
  await ui.submit()
  const paths=()=>ui.hits.map(hit=>hit.path[0].id).join('')
  assert.equal(paths(),'ba')
  ui.sortBy('大小')
  assert.equal(paths(),'ab')
  ui.sortBy('大小')
  assert.equal(paths(),'ba')
  ui.sortBy('时间')
  assert.equal(paths(),'ba')
  ui.sortBy('时间')
  assert.equal(paths(),'ab')
  ui.begin(0)
  ui.sortBy('名称')
  assert.equal(paths(),'ab')
  ui.batch=(_name,groups)=>ui.actions.push(groups[0].path[0].id)
  ui.apply('下载')
  assert.deepEqual(ui.actions,['a'])
  ui.aboutToDisappear()
})

test('the personal-space root ID stays scoped to that space and cannot become a free-standing cycle',async()=>{
  const home={...folder('0'),space:true,spaceId:'0'}
  const item={...file('2','name.txt'),spaceId:'0'}
  const calls=[]
  const run=path=>new DirectorySearch('tianyi',{async list(id){calls.push(id);return [item]}})
    .start(path,[],'name','全部',undefined,true)
  const result=await run([home])
  assert.deepEqual(result.groups[0].path,[home])
  await assert.rejects(run([{...home,space:false}]),/目录/)
  await assert.rejects(run([home,{...home,space:false}]),/目录/)
  assert.deepEqual(calls,['0'])
})

test('long-press selection follows the displayed file through final sorting, never a recycled index or an old search',async()=>{
  let release
  const blocker=new Promise(done=>{release=done})
  const first=file('old','name10.txt')
  const ui=finderView('quark',[first,folder('d')],{async list(){await blocker;return [file('child','name2.txt')]}})
  ui.downloadable=true
  const loading=ui.submit()
  await new Promise(done=>setImmediate(done))
  const menu=ui.hits[0]
  assert.equal(menu.file,first)
  release()
  await loading
  assert.equal(ui.hits[0].file.id,'child')
  ui.batch=(_verb,groups)=>ui.actions.push(groups[0].files[0].id)
  ui.begin(0,menu)
  ui.apply('下载')
  assert.deepEqual(ui.actions,['old'])
  ui.endSelection()
  ui.word='name2'
  ui.filter()
  await ui.submit()
  ui.begin(0,menu)
  ui.apply('下载')
  assert.deepEqual(ui.actions,['old'])
  assert.match(ui.errors.at(-1).message,/变化/)
  ui.aboutToDisappear()
})

test('a long-pressed row still toggles after a streamed append but rejects a replaced file or parent',()=>{
  const fileA=file('a','name1.txt'),fileB=file('b','name2.txt')
  const ui=finderView('quark',[fileA],{list:async()=>[]})
  ui.downloadable=true
  const path=[folder('root')]
  const show=files=>ui.display({groups:[{path,relative:'root',files}],directories:1,issues:[],issueCount:0})
  show([fileA])
  const bound=ui.hits[0]
  show([fileA,fileB])
  ui.begin(0,bound)
  assert.deepEqual(ui.chosen,[0])
  ui.toggle(0,bound)
  assert.deepEqual(ui.chosen,[])
  ui.toggle(0,{...bound,path:[...path]})
  ui.toggle(0,{...bound,file:{...fileA}})
  ui.toggle(1,bound)
  assert.deepEqual(ui.chosen,[])
  ui.toggle(0,bound)
  assert.deepEqual(ui.chosen,[0])
  ui.aboutToDisappear()
})

test('Baidu search excludes path-only personal entries, retaining independent share file IDs',()=>{
  const ui=finderView('baidu',[],{list:async()=>[]})
  ui.downloadable=true
  const hit={file:file('/name.pdf','name.pdf'),path:[]}
  assert.equal(ui.eligible(hit),false)
  ui.open('打开',hit)
  assert.match(ui.errors.pop().message,/百度.*刷新/)
  ui.open('复制名称',hit)
  assert.deepEqual(ui.actions,['复制名称'])
  hit.file.grant='12'
  assert.equal(ui.eligible(hit),true)
  hit.path=[folder('/path')]
  assert.equal(ui.eligible(hit),false)
  hit.path[0].grant='15'
  assert.equal(ui.eligible(hit),true)
  ui.aboutToDisappear()
  const guest=finderView('baidu',[],undefined,[],{fork:()=>{}})
  guest.downloadable=true
  assert.equal(guest.eligible({file:file('345','name.pdf'),path:[]}),true)
  assert.equal(guest.eligible({file:folder('/path'),path:[]}),false)
  guest.aboutToDisappear()
})
