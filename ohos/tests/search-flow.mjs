// Exercise the actual command handlers without rendering an ArkUI tree or contacting a source.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const read=file=>readFileSync(new URL('../entry/src/main/ets/search/'+file,import.meta.url),'utf8')
const view=read('SearchPanel.ets').split('export struct SearchPanel')[1].split('  @Builder')[0]
const code=[read('../core/Providers.ts'),read('../core/Links.ts'),read('Lookup.ts'),read('BuiltIn.ts'),read('SearchProbe.ts'),read('SearchFlow.ts'),
  read('SearchClient.ets'),'class SearchPanel'+view+'}'].join('\n')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'').replace(/@(State|Prop) /g,'')
const load=new Function('rcp','util','preferences','Scroller','Edge','pasteboard',stripTypeScriptTypes(code,{mode:'transform'})+
  '\nreturn {SearchFlow,SearchPanel,searchTerm,SearchHealth,parseLinks}')
const flush=()=>new Promise(resolve=>setImmediate(resolve))
const source=(key,kind='disk')=>({key,name:key,kind,baseUrl:'https://'+key+'.example.org',search:{
  request:{path:'/s?q=$'+'{keyword}&p=$'+'{page}'},response:{type:'json'},list:{path:'items'},
  map:{title:{path:'title'},detailUrl:{path:'link'},pass:{path:'pass'}}}})
const hit=name=>({title:name,link:'https://pan.quark.cn/s/'+name,pass:'Ab12',info:'',origin:'example'})
function mock(reply,db=new Map(),clipboard=()=>{throw Error('Read denied')}) {
  const calls=[]
  const rcp={Request:class{constructor(url){this.url=new URL(url)}},createSession(){
    return {close(){},cancel(){},async fetch(req){
      assert.equal(req.configuration.transfer.autoRedirect,false)
      calls.push(req.url)
      const value=await reply(req.url,req)
      req.destination(new TextEncoder().encode(JSON.stringify(value)).buffer)
      return {statusCode:value.statusCode??200}
    }}
  }}
  const preferences={getPreferencesSync:()=>({getSync:(key,other)=>db.get(key)??other,
    putSync:(key,value)=>db.set(key,value),flush:async()=>{}})}
  const {SearchPanel,SearchFlow,searchTerm,SearchHealth,parseLinks}=load(rcp,
    {TextDecoder:{create:()=>({decodeToString:data=>new TextDecoder().decode(data)})}},
    preferences,class{scrollEdge(){}},{Top:0},{getSystemPasteboard:()=>({getData:clipboard})})
  const panel=new SearchPanel()
  panel.getUIContext=()=>({getHostContext:()=>({})})
  panel.aboutToAppear()
  return {panel,calls,SearchFlow,searchTerm,SearchHealth,parseLinks,db}
}

test('first use keeps the keyword, filters rules by channel, enables one explicitly and sends no automatic search',async()=>{
  const {panel,calls,db}=mock(()=>({items:[hit('result')]}))
  panel.submit('资料')
  assert.equal(panel.catalog,false)
  assert.equal(panel.term,'资料')
  assert.equal(calls.length,0)
  assert.equal(panel.firstChoices().length,16)
  panel.catalogFor()
  assert.equal(panel.catalog,true)
  assert.equal(calls.length,0)
  assert.equal(panel.available().length,16)
  assert.ok(panel.available().every(rule=>rule.kind==='disk' && !rule.baseUrl.includes('github')))
  panel.channel=1
  panel.builtIns()
  assert.equal(panel.available().length,2)
  panel.channel=0
  panel.preview(JSON.stringify({rules:[source('alpha'),source('other','magnet'),source('beta')]}))
  assert.deepEqual(panel.available().map(s=>s.key),['alpha','beta'])
  assert.deepEqual(panel.selected(),[])
  await panel.save(panel.available()[0],false)
  assert.equal(panel.catalog,false)
  assert.equal(panel.term,'资料')
  assert.deepEqual(panel.selected().map(s=>s.key),['alpha'])
  assert.equal(calls.length,0)
  panel.submit(panel.term)
  panel.submit(panel.term)
  await flush()
  assert.equal(calls.length,1)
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

test('search keeps earlier batches stable, ranks native shares first without a single probe and allows restoring source order',async()=>{
  const other={...hit('external'),link:'https://catalog.example.org/details/42'}
  const bad={...hit('page'),link:'https://pan.quark.cn/login'}
  const phone={...hit('phone'),link:'https://yun.139.com/shareweb/#/w/i/share'}
  const {panel,calls}=mock(url=>({items:url.searchParams.get('p')==='1'?[other,bad,hit('native'),phone]:[hit('next')]}))
  panel.rules=[source('demo')]
  panel.submit('docs')
  await flush()
  const names=()=>panel.filtered().map(row=>row.title)
  assert.deepEqual(names(),['native','phone','external','page'])
  panel.more(false)
  await flush()
  assert.deepEqual(names(),['native','phone','external','page','next'])
  panel.setPreferred(false)
  assert.deepEqual(names(),['external','page','native','phone','next'])
  assert.equal(calls.length,2)
  assert.ok(calls.every(c=>c.hostname==='demo.example.org'))
})

const item=(title,link,pass='')=>({title,link,pass})
test('public checks are opt-in, fixed-origin, anonymous and classify only explicit provider replies',async()=>{
  const queries=[]
  const {panel,SearchHealth:state}=mock((url,req)=>{
    if(url.hostname==='demo.example.org')return {items:[
      item('expired','https://pan.xunlei.com/s/expired'),
      item('locked','https://cloud.189.cn/t/Locked'),
      item('live','https://pan.baidu.com/s/1Open_2'),
      item('empty','https://www.123pan.com/s/nothing')
    ]}
    queries.push(req)
    switch(url.hostname){
      case 'api-pan.xunlei.com': return {share_status:'EXPIRED'}
      case 'cloud.189.cn': return {shareType:3,fileId:'file',fileName:'private'}
      case 'pan.baidu.com': return {errno:0,list:[{fs_id:1}]}
      case 'yun.123pan.cn': return {code:0,data:{InfoList:[]}}
    }
    throw Error('unexpected host')
  })
  panel.rules=[source('demo')]
  panel.setChecks(true)
  panel.submit('test')
  await flush()
  assert.equal(queries.length,4)
  for(const req of queries){
    assert.equal(req.configuration.transfer.autoRedirect,false)
    assert.ok(!req.content && !req.headers.Authorization && !req.headers.Cookie)
    assert.doesNotMatch(req.url.href,/pass|pwd|accessCode|authorization|token|test/i)
  }
  assert.equal(queries.find(r=>r.url.hostname==='pan.baidu.com').url.searchParams.get('shorturl'),'Open_2')
  assert.deepEqual(panel.filtered().map(row=>[row.title,row.health]),[
    ['live',state.Valid],['locked',state.Unknown],['expired',state.Invalid],['empty',state.Invalid]])
  const [live]=panel.filtered()
  panel.healthFilter=state.Invalid
  assert.equal(panel.active(live),false)
  assert.deepEqual(panel.filtered().map(r=>r.title),['expired','empty'])
  panel.clearFilters()
  assert.equal(panel.filtered().length,4)
})

test('checking published results updates labels in place, never requests private URLs or foreign origins',async()=>{
  const rows=[
    item('expired','https://cloud.189.cn/t/gone'),
    item('valid','https://pan.xunlei.com/s/live'),
    item('signed','https://pan.baidu.com/s/1Photo?sig=secret'),
    item('locked','https://pan.baidu.com/s/1Protected','q123'),
    item('query','https://cloud.189.cn/t/share?pwd=Ax12'),
    item('hash','https://pan.xunlei.com/s/hit#access_token=private'),
    item('port','https://pan.baidu.com:8443/s/1hidden'),
    item('notOfficial','https://attacker.123123.com/s/sample'),
    item('hostSuffix','https://pan.baidu.com.evil.invalid/s/1sample'),
    item('hostPrefix','https://x.cloud.189.cn/t/secret'),
    item('unsupported','https://www.feijipan.com/#/s/Share123'),
    item('credentials','https://user:private@pan.baidu.com/s/1hidden'),
    item('local','https://127.0.0.1/s/1local')
  ]
  const {panel,calls,SearchHealth:state,db}=mock(url=>{
    if(url.hostname==='demo.example.org')return {items:rows}
    if(url.hostname==='cloud.189.cn')return {errorCode:'ShareNotFound'}
    return {share_status:'OK',files:[{id:'file'}]}
  })
  panel.rules=[source('demo')]
  panel.submit('docs')
  await flush()
  const initial=panel.filtered().map(row=>row.title)
  assert.equal(calls.length,1)
  assert.equal(initial.includes('credentials')||initial.includes('local'),false)
  const first=panel.filtered()[0]
  panel.setChecks(true)
  await flush()
  assert.deepEqual(calls.map(url=>url.hostname),['demo.example.org','cloud.189.cn','api-pan.xunlei.com'])
  assert.deepEqual(panel.filtered().map(row=>row.title),initial)
  assert.equal(panel.active(first),false)
  assert.deepEqual(panel.filtered().slice(0,2).map(row=>row.health),[state.Invalid,state.Valid])
  assert.ok(panel.filtered().slice(2).every(row=>row.health===state.Unknown))
  assert.equal(db.size,0)
  panel.setChecks(false)
  panel.setChecks(true)
  await flush()
  assert.equal(calls.length,3,'completed rows must not be probed twice')
})

test('redirects, oversized responses, password challenges and throttling are never proof of expiry',async()=>{
  const {panel,calls,SearchHealth:state}=mock(url=>{
    if(url.hostname==='demo.example.org')return {items:[
      item('redirect','https://pan.baidu.com/s/1R'),
      item('oversized','https://pan.baidu.com/s/1L'),
      item('challenge','https://pan.baidu.com/s/1A'),
      item('blocked','https://www.123pan.com/s/limited'),
      item('waiting','https://yun.123pan.cn/s/later'),
    ]}
    if(url.hostname==='yun.123pan.cn')return {statusCode:429,code:1,msg:'分享已取消'}
    switch(url.searchParams.get('shorturl')){
      case 'R':return {statusCode:302,location:'https://127.0.0.1',errno:0,list:[]}
      case 'L':return {errno:0,list:[],padding:'x'.repeat(131072)}
      default:return {errno:-62,message:'访问受限，验证码已失效'}
    }
  })
  panel.rules=[source('demo')]
  panel.setChecks(true)
  panel.submit('test')
  await flush()
  assert.equal(calls.length,5)
  assert.equal(calls.filter(u=>u.hostname==='yun.123pan.cn').length,1)
  assert.ok(panel.found.slice(0,4).every(row=>row.health===state.Unknown))
  assert.equal(panel.found.at(-1).health,state.Unchecked)
})

test('each explicit check is limited to 15, later batches do not move preceding rows',async()=>{
  const rows=Array.from({length:17},(_,i)=>item('row'+i,'https://pan.baidu.com/s/1Id'+i))
  const {panel,calls,SearchHealth:state}=mock(url=>url.hostname==='demo.example.org'?{items:rows}:
    {errno:0,list:url.searchParams.get('shorturl')==='Id16'?[{fs_id:1}]:[]})
  panel.rules=[source('demo')]
  panel.setChecks(true)
  panel.submit('docs')
  await flush()
  assert.equal(calls.length,16)
  assert.equal(panel.unchecked(),true)
  assert.ok(panel.found.slice(0,15).every(row=>row.health===state.Invalid))
  assert.ok(panel.found.slice(15).every(row=>row.health===state.Unchecked))
  panel.setChecks(true)
  await flush()
  assert.equal(calls.length,18)
  assert.equal(panel.unchecked(),false)
  assert.deepEqual(panel.found.map(row=>row.title),rows.map(row=>row.title))
  assert.equal(panel.found.at(-1).health,state.Valid)
})

test('stopping checks keeps unverified results and editing the term rejects stale completions',async()=>{
  for(const edit of [false,true]){
    let release
    const {panel,calls,SearchHealth:state}=mock(url=>url.hostname==='demo.example.org'?
      {items:[item(url.searchParams.get('q'),'https://pan.baidu.com/s/1sample')]}:new Promise(resolve=>release=resolve))
    panel.rules=[source('demo')]
    panel.setChecks(true)
    panel.submit('old')
    await flush()
    assert.equal(panel.checking,true)
    if(edit){
      panel.editTerm('new')
      panel.submit('new')
    }else panel.stop()
    release({errno:0,list:[{fs_id:'123'}]})
    await flush()
    assert.equal(panel.loading,false)
    assert.equal(panel.found.length,1)
    assert.equal(panel.found[0].title,edit?'new':'old')
    assert.equal(panel.found[0].health,state.Unchecked)
    assert.equal(calls.length,edit?3:2)
  }
})

test('a slow search source does not block an earlier checked batch or move it after a better later result',async()=>{
  let release
  const {panel,SearchHealth:state}=mock(url=>{
    if(url.hostname==='alpha.example.org')return {items:[item('early','https://pan.baidu.com/s/1early')]}
    if(url.hostname==='beta.example.org')return new Promise(resolve=>release=resolve)
    return {errno:0,list:url.searchParams.get('shorturl')==='late'?[{fs_id:1}]:[]}
  })
  panel.rules=[source('alpha'),source('beta')]
  panel.setChecks(true)
  panel.submit('docs')
  await flush()
  assert.equal(panel.loading,true)
  assert.deepEqual(panel.found.map(r=>r.health),[state.Invalid])
  release({items:[item('late','https://pan.baidu.com/s/1late')]})
  await flush()
  assert.deepEqual(panel.found.map(r=>r.health),[state.Invalid,state.Valid])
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

test('a late exact-link code updates a visible result without reordering or exposing an unchecked batch',async()=>{
  let release
  const empty={...hit('transfer'),pass:''}
  const {panel,SearchHealth}=mock(url=>url.hostname.startsWith('alpha.')?
    {items:[empty]}:new Promise(resolve=>{release=resolve}))
  panel.rules=[source('alpha'),source('beta')]
  const opened=[]
  panel.onLink=value=>opened.push(value)
  panel.submit('transfer')
  await flush()
  const before=panel.found
  assert.equal(before[0].pass,'')
  release({items:[{...empty,pass:'Z7jk',title:'other'}]})
  await flush()
  assert.equal(panel.found[0].pass,'Z7jk')
  assert.notEqual(panel.found,before)
  assert.equal(panel.found.length,1)
  const [row]=panel.found
  assert.equal(row.origin,'alpha')
  assert.equal(row.health,SearchHealth.Unchecked)
  panel.choose(row)
  assert.deepEqual(opened,[empty.link+' 提取码: Z7jk'])
})

test('only a code that will open the exact result can claim it before a later source',async()=>{
  for(const [link,first,later] of [
    ['https://pan.quark.cn/s/example','12345','Z7jk'],
    ['https://pan.baidu.com/s/1example','none1','Bb66'],
    ['https://mypikpak.com/s/example','abc','longCode']
  ]){
    let release
    const row={...hit('example'),link,pass:first}
    const {panel,parseLinks}=mock(url=>url.hostname.startsWith('early.')?{items:[row]}:
      new Promise(resolve=>{release=resolve}))
    panel.rules=[source('early'),source('late')]
    const opened=[]
    panel.onLink=value=>opened.push(...parseLinks(value))
    panel.submit('example')
    await flush()
    assert.equal(panel.found[0].pass,'')
    release({items:[{...row,pass:later}]})
    await flush()
    assert.equal(panel.found.length,1)
    assert.equal(panel.found[0].pass,later)
    panel.choose(panel.found[0])
    assert.deepEqual(opened.map(item=>[item.url,item.code]),[[link,later]])
  }
})

test('embedded codes win before same-page deduplication, with no duplicate label on copy or open',async()=>{
  const plain=hit('plain')
  const embedded={...hit('embedded'),link:'https://pan.quark.cn/s/embedded?pwd=Z7jk'}
  const ali={...hit('alias'),link:'https://www.alipan.com/s/alias?accessCode=A912'}
  const fast={...hit('transfer'),link:'https://www.alipan.com/t/transfer'}
  const {panel,parseLinks}=mock(()=>({items:[{...plain,pass:'12345'},plain,embedded,ali,fast]}))
  panel.rules=[source('one')]
  panel.submit('example')
  await flush()
  assert.deepEqual(panel.found.map(row=>row.pass),['Ab12','Z7jk','A912',''])
  const values=[]
  panel.onLink=value=>values.push(value)
  for(const row of panel.found)panel.choose(row)
  assert.deepEqual(values,[plain.link+' 提取码: Ab12',embedded.link,ali.link,fast.link])
  assert.deepEqual(values.map(text=>parseLinks(text)[0].code),panel.found.map(row=>row.pass))
})

test('same-page, later-page and in-flight results preserve the first valid pass and probe identity',async()=>{
  const empty={...hit('original'),pass:''}
  const enriched={...empty,title:'duplicate',pass:'Se42'}
  const {panel,SearchFlow,SearchHealth}=mock(()=>({items:[empty,{...empty,pass:'wrong code'},enriched,hit('original')]}))
  panel.rules=[source('alpha')]
  panel.submit('query')
  await flush()
  assert.equal(panel.found[0].pass,'Se42')
  assert.equal(panel.found.length,1)
  const flow=new SearchFlow()
  const [a,b]=flow.start('test',[source('a'),source('b')])
  flow.receive(a,[{...empty,pass:'12345'}],true)
  const probe=flow.rows[0]
  flow.receive(b,[{...empty,pass:'malformed!'}],true)
  assert.equal(probe.pass,'')
  const [a2,b2]=flow.take(false)
  flow.receive(a2,[enriched],true)
  flow.settle(probe,SearchHealth.Valid,0)
  flow.receive(b2,[hit('original')],true)
  const [row]=flow.rows
  assert.equal(row.pass,'Se42')
  assert.equal(row.position,probe.position)
  assert.equal(row.batch,probe.batch)
  assert.equal(row.health,SearchHealth.Valid)
  assert.equal(row.title,empty.title)
  assert.equal(flow.rows.length,1)
  assert.equal(flow.canLoad(),false)
})

test('pasted sources stay local until an explicit one-tap search of the chosen endpoint',async()=>{
  let reads=0
  const {panel,calls,db}=mock(()=>({items:[hit('result')]}),new Map(),async()=>{
    reads++
    return {getPrimaryText:()=>JSON.stringify([source('first'),source('other','magnet'),source('chosen')])}
  })
  panel.editTerm(' 网盘资料 ')
  assert.equal(reads,0)
  await panel.pasteRules()
  assert.equal(reads,1)
  assert.equal(panel.custom,'')
  assert.deepEqual(panel.available().map(row=>row.key),['first','chosen'])
  assert.equal(db.size,0)
  await panel.save(panel.pending[1],false,true)
  await panel.save({...panel.pending[0],baseUrl:'https://switched.example.org'},false,true)
  assert.equal(calls.length,0)
  assert.deepEqual(panel.rules,[])
  const picked=panel.available()[1]
  await Promise.all([panel.save(picked,false,true),panel.save(picked,false,true)])
  await flush()
  assert.equal(panel.catalog,false)
  assert.deepEqual(calls.map(url=>url.host),['chosen.example.org'])
  assert.equal(calls[0].searchParams.get('q'),'网盘资料')
  assert.equal(db.has('recent'),false)
  assert.deepEqual(panel.found.map(row=>row.title),['result'])
  panel.catalogFor()
  await panel.save(panel.available()[0],false,true)
  assert.equal(calls.length,1)
  assert.equal(panel.rules.length,1)
})

test('a denied, cancelled or unrelated clipboard read does not reveal text or re-open sources',async()=>{
  let resolveRead
  const {panel,calls,db}=mock(()=>assert.fail(),new Map(),()=>new Promise(r=>{resolveRead=r}))
  const pending=panel.pasteRules()
  panel.back()
  resolveRead({getPrimaryText:()=>assert.fail('late clipboard read')})
  await pending
  assert.equal(panel.catalog,false)
  const invalid=panel.pasteRules()
  resolveRead({getPrimaryText:()=>'private document'})
  await invalid
  assert.equal(panel.custom,'')
  assert.equal(panel.note.includes('private document'),false)
  assert.deepEqual(panel.pending,[])
  assert.deepEqual([calls.length,db.size],[0,0])
  const denied=mock(()=>assert.fail()).panel
  await denied.pasteRules()
  assert.equal(denied.pasting,true)
})

test('closing the catalog, changing the term or leaving mid-save never starts a background search',async()=>{
  for (const cancel of [p=>p.back(),p=>{p.back();p.catalogFor()},p=>p.editTerm('changed'),p=>p.aboutToDisappear()]) {
    const {panel,calls}=mock(()=>assert.fail())
    panel.editTerm('old')
    panel.catalogFor()
    panel.preview(JSON.stringify(source('pick')))
    let settle
    panel.store.flush=()=>new Promise(r=>{settle=r})
    const saving=panel.save(panel.available()[0],false,true)
    cancel(panel)
    settle()
    await saving
    await flush()
    assert.equal(calls.length,0)
  }
})

test('first-use rows expose the actual channel and never submit until the chosen action asks',async()=>{
  const {panel,calls,db}=mock(()=>({items:[]}))
  const defaults=panel.firstChoices()
  assert.equal(defaults.length,16)
  assert.ok(defaults.every(row=>row.kind==='disk'))
  const term='项目资料'
  panel.editTerm(term)
  assert.equal(calls.length,0)
  await panel.pickFirst(defaults[0],false)
  await flush()
  assert.equal(panel.catalog,false)
  assert.equal(panel.term,term)
  assert.equal(calls.length,0)
  assert.deepEqual(panel.selected().map(row=>row.key),[defaults[0].key])
  panel.catalogFor()
  panel.toggle(defaults[0].key,false)
  panel.back()
  const {panel:again,calls:requests}=mock(()=>({items:[]}),db)
  assert.equal(again.firstChoices().length,15)
  assert.ok(!again.firstChoices().some(row=>row.key===defaults[0].key))
  again.editTerm(term)
  await again.pickFirst(again.rules[0],true)
  await flush()
  assert.deepEqual(requests.map(u=>u.origin),[defaults[0].baseUrl])
  assert.equal(again.current,term)
  assert.equal(again.rules.length,1)
  assert.equal(again.catalog,false)
})

test('first-use choices reject stale channels, substituted rules and old taps',async()=>{
  const {panel,calls}=mock(()=>({items:[]}))
  const [sample,choice]=panel.firstChoices()
  panel.editTerm('资源')
  panel.channel=1
  assert.equal(panel.firstChoices().length,2)
  await panel.pickFirst(sample,true)
  panel.channel=0
  await panel.pickFirst({...sample,baseUrl:'https://different.example.org'},true)
  await panel.pickFirst(source('pasted'),true)
  assert.deepEqual([panel.rules,calls],[[],[]])
  await panel.pickFirst(choice,true)
  await panel.pickFirst(sample,true)
  await flush()
  assert.deepEqual(calls.map(u=>u.origin),[choice.baseUrl])
  assert.deepEqual(panel.rules.map(r=>r.key),[choice.key])
})

test('editing, leaving or entering source management during a one-tap save cancels dispatch',async()=>{
  for(const cancel of [p=>p.back(),p=>p.catalogFor(),p=>{p.editTerm('其他');p.editTerm('开始')},p=>p.aboutToDisappear()]){
    const {panel,calls}=mock(()=>assert.fail())
    panel.editTerm('开始')
    let finish
    panel.store.flush=()=>new Promise(r=>{finish=r})
    const choose=panel.pickFirst(panel.firstChoices()[0],true)
    cancel(panel)
    finish()
    await choose
    await flush()
    assert.equal(calls.length,0)
    assert.equal(panel.saving,false)
  }
})

test('quick source switches affect the next explicit search and never another channel or an active query',async()=>{
  const {panel,calls}=mock(()=>({items:[]}))
  panel.rules=[source('one'),source('two'),source('other','magnet')]
  panel.editTerm('test')
  panel.toggle('other',false)
  panel.toggle('one',false)
  assert.deepEqual(panel.disabled,['one'])
  assert.deepEqual(calls,[])
  panel.submit(panel.term)
  panel.toggle('two',false)
  await flush()
  assert.deepEqual(calls.map(url=>url.host),['two.example.org'])
  assert.deepEqual(panel.disabled,['one'])
  panel.editTerm('')
  panel.toggle('two',false)
  assert.deepEqual(panel.selected(),[])
  assert.equal(panel.catalog,false)
  panel.toggle('one',true)
  assert.deepEqual(panel.selected(),[])
})

test('a disabled custom entry keeps its domain if it uses the key of a built-in source',async()=>{
  const {panel,calls}=mock(()=>({items:[]}))
  const builtin=panel.firstChoices()[0]
  const custom=source(builtin.key)
  panel.rules=[custom]
  panel.disabled=[custom.key]
  panel.editTerm('文档')
  await panel.pickFirst(builtin,true)
  assert.deepEqual(calls,[])
  await panel.pickFirst(custom,true)
  await flush()
  assert.deepEqual(calls.map(url=>url.origin),[custom.baseUrl])
  assert.deepEqual(panel.rules,[custom])
})

test('back from manual source input restores the page that opened it and keeps the keyword',()=>{
  for (const enteredFromList of [true,false]) {
    const {panel,calls}=mock(()=>assert.fail())
    panel.editTerm('计划')
    if(enteredFromList)panel.catalogFor()
    panel.catalogFor(true)
    panel.custom='draft'
    assert.equal(panel.back(),true)
    assert.equal(panel.pasting,false)
    assert.equal(panel.catalog,enteredFromList)
    if(enteredFromList) {
      assert.ok(panel.available().length)
      assert.equal(panel.back(),true)
    }
    assert.equal(panel.catalog,false)
    assert.equal(panel.term,'计划')
    assert.equal(panel.custom,'draft')
    assert.equal(calls.length,0)
  }
})
