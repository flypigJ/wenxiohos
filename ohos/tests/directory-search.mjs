import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const src=['Files.ts','DirectorySearchModel.ts','DirectorySearch.ets'].map(name=>
  readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('AccountStore','DriveLogin',stripTypeScriptTypes(src,{mode:'transform'})+
  '\nreturn {DirectoryHistory, DirectorySearch, directoryTypes, matchesDirectory, directorySelection}')
const store={version:0,watching(platform){
  assert.notEqual(platform,'github')
  const version=this.version
  return ()=>version===this.version
}}
const {DirectoryHistory,DirectorySearch,directoryTypes,matchesDirectory,directorySelection}=load(store,
  {expired:err=>err.message==='登录已过期，请重新登录'})
const file=(id,name=id)=>({id,name,folder:false,bytes:31,download:'',thumbnail:'https://example.org/t'})
const folder=(id,name=id)=>({id,name,folder:true,bytes:0,download:''})
const query=()=>({list:async()=>{throw Error('unexpected read')}})

test('category and name filters match upstream CloudSearchCategory and accept an explicit category without a keyword',async()=>{
  assert.deepEqual(directoryTypes,['全部','视频','文档','图片','音频','压缩包','文件夹','其他'])
  for(const [name,type] of [['Movie.MP4','视频'],['stream.ts','视频'],['Book.epub','文档'],['Sheet.XLSX','文档'],
    ['readme','文档'],['notes.txt.zip','文档'],['Project.tsx','文档'],['Avatar.avif','图片'],['Radio.opus','音频'],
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
  assert.equal(result.partial,true)
  const limited=await new DirectorySearch('quark',query()).start([],Array.from({length:5010},(_,i)=>file('f'+i)),'f')
  assert.equal(limited.matches,5000)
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

test('a file and a folder with the same numeric ID are independent in either order', async () => {
  const rows = [file('42','demo.txt'), folder('42','sub')]
  for (const root of [rows, rows.slice().reverse()]) {
    const drive = {list: async id => {assert.equal(id, '42'); return [file('43', 'demo-child.txt')]}}
    const state = await new DirectorySearch('pan123', drive).start([], root, 'demo')
    assert.equal(state.partial, false)
    assert.deepEqual(state.groups.map(group => group.files[0].name), ['demo.txt','demo-child.txt'])
  }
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
  for(const platform of ['aliyun','tianyi','c139','wopan']){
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

test('a cancelled Weiyun search never shares mutable parent mappings with the browser',async()=>{
  let finish,closed=0
  const owner={list(){throw Error('shared browser read')},forkReader:()=>({
    list:()=>new Promise(resolve=>{finish=resolve}),close(){closed++}
  })}
  const task=new DirectorySearch('weiyun',owner)
  const read=task.start([],[folder('p')],'q')
  task.cancel()
  await assert.rejects(read,/停止/)
  finish([])
  assert.equal(closed,1)
})

test('a failed root refresh cannot pass off the current folder as a global search',async()=>{
  const job=new DirectorySearch('baidu',{list:async()=>{throw new Error('目录读取失败')}})
  await assert.rejects(job.start([folder('d')],[file('x')],'x','全部',undefined,true),/目录读取失败/)
})
