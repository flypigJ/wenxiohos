// Exercise the actual command handlers without rendering an ArkUI tree or contacting a source.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const read=file=>readFileSync(new URL('../entry/src/main/ets/search/'+file,import.meta.url),'utf8')
const view=read('SearchPanel.ets').split('export struct SearchPanel')[1].split('  @Builder')[0]
const code=[read('Lookup.ts'),read('SearchFlow.ts'),read('SearchClient.ets'),'class SearchPanel'+view+'}'].join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'').replace(/@(State|Prop) /g,'')
const load=new Function('rcp','util','preferences','Scroller','Edge',stripTypeScriptTypes(code,{mode:'transform'})+
  '\nreturn {SearchFlow,SearchPanel,searchTerm}')
const flush=()=>new Promise(resolve=>setImmediate(resolve))
const source=(key,kind='disk')=>({key,name:key,kind,baseUrl:'https://'+key+'.example.org',search:{
  request:{path:'/s?q=$'+'{keyword}&p=$'+'{page}'},response:{type:'json'},list:{path:'items'},
  map:{title:{path:'title'},detailUrl:{path:'link'},pass:{path:'pass'}}}})
const hit=name=>({title:name,link:'https://pan.quark.cn/s/'+name,pass:'Ab12',info:'',origin:'example'})
function mock(reply,db=new Map()) {
  const calls=[]
  const rcp={Request:class{constructor(url){this.url=new URL(url)}},createSession(){
    return {close(){},cancel(){},async fetch(req){
      assert.equal(req.configuration.transfer.autoRedirect,false)
      calls.push(req.url)
      const value=await reply(req.url)
      req.destination(new TextEncoder().encode(JSON.stringify(value)).buffer)
      return {statusCode:value.statusCode??200}
    }}
  }}
  const preferences={getPreferencesSync:()=>({getSync:(key,other)=>db.get(key)??other,
    putSync:(key,value)=>db.set(key,value),flush:async()=>{}})}
  const {SearchPanel,SearchFlow,searchTerm}=load(rcp,
    {TextDecoder:{create:()=>({decodeToString:data=>new TextDecoder().decode(data)})}},
    preferences,class{scrollEdge(){}},{Top:0})
  const panel=new SearchPanel()
  panel.getUIContext=()=>({getHostContext:()=>({})})
  panel.aboutToAppear()
  return {panel,calls,SearchFlow,searchTerm,db}
}

test('first use keeps the keyword, filters rules by channel, enables one explicitly and sends no automatic search',async()=>{
  const {panel,calls,db}=mock(url=>url.hostname==='raw.githubusercontent.com'?
    {rules:[source('alpha'),source('other','magnet'),source('beta')]}:{items:[hit('result')]})
  panel.submit('资料')
  assert.equal(panel.catalog,true)
  assert.equal(calls.length,0)
  await panel.fetchGroup()
  assert.equal(calls.length,1)
  assert.equal(calls[0].search,'')
  assert.deepEqual(panel.available().map(s=>s.key),['alpha','beta'])
  assert.deepEqual(panel.selected(),[])
  await panel.save(panel.available()[0],false)
  assert.equal(panel.catalog,false)
  assert.equal(panel.term,'资料')
  assert.deepEqual(panel.selected().map(s=>s.key),['alpha'])
  assert.equal(calls.length,1)
  panel.submit(panel.term)
  panel.submit(panel.term)
  await flush()
  assert.equal(calls.length,2)
  assert.equal(calls.at(-1).host,'alpha.example.org')
  assert.equal(calls.at(-1).searchParams.get('q'),'资料')
  assert.equal(db.has('recent'),false)
  const restored=mock(()=>({items:[]}),db)
  assert.deepEqual(restored.panel.selected().map(s=>s.key),['alpha'])
  restored.panel.catalogFor()
  restored.panel.toggle('alpha',false)
  assert.deepEqual(restored.panel.selected(),[])
  restored.panel.toggle('alpha',true)
  assert.equal(restored.panel.catalog,false)
  assert.equal(restored.calls.length,0)
})

test('late responses, edits, filters, old rows, inertial scrolling and leaving cannot open another result',async()=>{
  let release
  const {panel,calls}=mock(url=>url.searchParams.get('q')==='slow'?new Promise(r=>{release=r}):{items:[hit('fresh')]})
  const opened=[]
  panel.rules=[source('alpha')]
  panel.onLink=value=>opened.push(value)
  panel.submit('slow')
  panel.editTerm('fast')
  assert.equal(panel.loading,false)
  panel.submit('fast')
  await flush()
  release({items:[hit('late')]})
  await flush()
  assert.equal(calls.length,2)
  assert.deepEqual(panel.found.map(row=>row.title),['fresh'])
  const [old]=panel.found
  panel.flow.scroll(true)
  panel.choose(old)
  panel.flow.scroll(false,1000)
  assert.equal(panel.flow.canOpen(old,'fast',1050),false)
  assert.equal(panel.flow.canOpen(old,'fast',1150),true)
  panel.negative='fresh'
  panel.choose(old)
  panel.clearFilters()
  panel.choose(old)
  assert.deepEqual(opened,['https://pan.quark.cn/s/fresh 提取码: Ab12'])
  panel.editTerm('')
  assert.equal(panel.found.length,0)
  panel.choose(old)
  panel.submit('fast')
  await flush()
  panel.choose(old)
  assert.equal(opened.length,1)
  panel.aboutToDisappear()
  panel.choose(panel.found[0])
  assert.equal(opened.length,1)
})

test('a retry only touches failed sources at their failed page, while successful sources advance independently',async()=>{
  let beta=0
  const {panel,calls}=mock(url=>{
    if(url.host.startsWith('beta.') && ++beta===1) return {statusCode:503}
    return {items:[hit(url.hostname[0]+url.searchParams.get('p'))]}
  })
  panel.rules=[source('alpha'),source('beta')]
  panel.submit('cloud')
  await flush()
  assert.deepEqual(panel.failed,['beta'])
  assert.equal(panel.canLoad,true)
  panel.more(false)
  await flush()
  assert.deepEqual(panel.failed,['beta'])
  panel.more(true)
  await flush()
  assert.deepEqual(panel.failed,[])
  panel.more(false)
  await flush()
  assert.deepEqual(calls.map(url=>url.host[0]+url.searchParams.get('p')),['a1','b1','a2','b1','a3','b2'])
  assert.deepEqual(panel.found.map(row=>row.title),['a1','a2','b1','a3','b2'])
})

test('non-paged, repeated, empty or capped sources stop without a loop; stopping keeps only unfinished jobs for retry',()=>{
  const {SearchFlow,searchTerm}=mock(()=>({}))
  const flow=new SearchFlow()
  assert.equal(searchTerm(' \n '),'')
  assert.equal(searchTerm('a'.repeat(121)),'')
  const one=source('one')
  one.search.request.path='/s'
  const repeat=source('repeat')
  const post=source('post')
  post.search.request={path:'/s',method:'POST',body:{data:{page:'$'+'{page}'}}}
  const [a,b,c]=flow.start('test',[one,repeat,post])
  flow.receive(a,[hit('x')],true)
  flow.receive(b,[hit('x')],true)
  flow.stop()
  assert.deepEqual(flow.failures(),['post'])
  const [retry]=flow.take(true)
  assert.equal(flow.receive(c,[hit('stale')],true),false)
  assert.equal(flow.receive(retry,[hit('z')],true),true)
  const next=flow.take(false)
  assert.deepEqual(next.map(j=>j.source.key),['repeat','post'])
  flow.receive(next[0],[hit('x')],true)
  flow.receive(next[1],[],true)
  assert.equal(flow.canLoad(),false)
  assert.deepEqual(flow.rows.map(row=>row.title),['x','z'])
  let [job]=flow.start('limit',[repeat])
  for(let i=1;i<=10;i++){
    assert.equal(job.page,i)
    flow.receive(job,[hit(String(i))],true)
    ;[job]=flow.take(false)
  }
  assert.equal(job,undefined)
})
