// Run the real SQL against an in-memory SQLite DB. No real credentials,
// HarmonyOS files, device storage or network requests are used here.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { DatabaseSync } from 'node:sqlite'
import { createHash, randomUUID } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const code=['core/Providers.ts','core/Links.ts','cloud/AccountCookies.ets','media/CloudMarks.ets','cloud/AccountStore.ets','cloud/Files.ts','cloud/NameTransliterator.ets','cloud/FileFavorites.ets',
  'cloud/ContentLinks.ts','cloud/Personal.ets','cloud/DriveLogin.ets'].map(file=>
  readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('relationalStore','preferences','webview','util','cookieSignal','loginSites','rcp','hash',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {AccountStore,FileFavorites,DriveLogin,visibleFavorites,moveFavorite}')

async function setup(database=new DatabaseSync(':memory:')){
  const db={
    async executeSql(sql,args=[]){database.prepare(sql).run(...args)},
    async querySql(sql,args=[]){
      const rows=database.prepare(sql).all(...args)
      let i=-1
      return {goToNextRow:()=>++i<rows.length,getString:n=>Object.values(rows[i])[n],getLong:n=>Object.values(rows[i])[n],close(){}}
    },
    async createTransaction(){
      database.exec('BEGIN')
      return {execute:db.executeSql,commit:async()=>database.exec('COMMIT'),rollback:async()=>database.exec('ROLLBACK')}
    }
  }
  const relationalStore={SecurityLevel:{S4:4},async getRdbStore(ctx,config){
    assert.equal(config.name,'wenxi_accounts.db')
    assert.equal(config.encrypt,true)
    assert.equal(config.securityLevel,4)
    assert.equal(config.allowRebuild,false)
    return db
  }}
  const preferences={getPreferencesSync:()=>({getSync:()=>false})}
  const state={cookie:'',uid:'',calls:[]}
  const web={WebCookieManager:{fetchCookie:async(url,priv)=>priv?state.cookie:'',clearAllCookiesSync(){state.cookie=''}},
    WebStorage:{deleteAllData(){}}}
  const rcp={Request:class{constructor(url,method,headers){this.url=new URL(url);this.method=method;this.headers=headers}},
    createSession(config){return {close(){},async fetch(req){
      const path=req.url.pathname
      state.calls.push([req.method,req.url.host,path,req.headers.Cookie,config.requestConfiguration.transfer.autoRedirect])
      const result=path==='/1/clouddrive/member'?{status:200,data:{nickname:'同名用户',total_capacity:100,use_capacity:10}}:
        path==='/1/clouddrive/file/sort'?{status:200,data:{list:[]}}:
        path==='/account/info'?{success:true,data:{uid:state.uid,nickname:'同名用户',mobile:'10000000000'}}:{}
      if(path==='/account/info' && state.afterIdentity) await state.afterIdentity()
      return {statusCode:200,toString:()=>JSON.stringify(result)}
    }}}}
  const {AccountStore:store,FileFavorites,DriveLogin,visibleFavorites,moveFavorite}=load(relationalStore,preferences,web,
    {generateRandomUUID:()=>randomUUID(),TextEncoder:class{encodeInto(text){return new TextEncoder().encode(text)}}},async()=>false,()=>[],rcp,
    {createHash(name){ const h=createHash(name);return {update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')} }})
  await store.init({})
  const login=async(subject,platform='quark',suffix='one')=>{
    await store.prepareLogin()
    const auth={platform,subject,access:platform==='baidu'?'BDUSS=synthetic-'+subject:'__pus=synthetic-'+subject+'; __puus='+suffix,cookie:platform!=='aliyun',device:'',client:''}
    if(platform==='wopan'){auth.cookie=false;auth.access='fixture'}
    if(platform==='tianyi')auth.access='LOGIN_USER=fixture'
    if(platform==='c139')auth.access='skey=fixture'
    await store.accept(store.begin(auth),auth,subject,subject)
    store.finishLogin()
    return FileFavorites.bind(platform)
  }
  const stored=()=>database.prepare('SELECT * FROM file_favorites').all()
  const webLogin=async(uid,nonce,platform='quark')=>{
    await store.prepareLogin()
    state.uid=uid
    state.cookie='__pus=synthetic-'+nonce+'; __puus=test-'+nonce
    let opened=false
    const watch=new DriveLogin()
    watch.start(platform,account=>{opened=true;account.close()},undefined,true)
    await new Promise(done=>setImmediate(done))
    watch.stop()
    store.finishLogin()
    return opened
  }
  return {store,login,webLogin,state,FileFavorites,stored,database,visibleFavorites,moveFavorite}
}

const file=(id='file',name='Study.pdf')=>({id,name,folder:false,bytes:123,modified:10000,
  grant:'private-grant',download:'https://dl.example.org/signed',thumbnail:'https://img.example.org/preview',
  cookie:'secret-cookie'})
const folder=(id='parent')=>({...file(id,'Folder'),folder:true,bytes:0})

test('directory history is encrypted, scoped, serial and removed atomically with the account',async t=>{
  const {login,store,database}=await setup()
  t.after(()=>database.close())
  const rows=()=>database.prepare('SELECT * FROM directory_history ORDER BY rowid').all()
  assert.equal(store.directoryHistory('quark','all'),undefined)
  await login('first')
  const one=store.ownerId('quark')
  const dir=store.directoryHistory('quark','private directory')
  assert.equal(await dir.records(),'')
  assert.deepEqual(rows(),[])
  await dir.records('[]')
  await dir.records('["term"]')
  assert.match(rows()[0].scope,/^[a-f0-9]{64}$/)
  const second=store.directoryHistory('quark','private directory')
  assert.equal(await second.records(),'["term"]')
  await second.records('')
  await assert.rejects(dir.records('["late"]'))
  assert.deepEqual(rows(),[])
  await second.records('[]')
  await assert.rejects(dir.records('["old view"]'))
  await second.records('')
  for(const scope of ['all','private directory']){
    const part=store.directoryHistory('quark',scope)
    assert.equal(await part.records(),'')
    await part.records('[]')
    await part.records(JSON.stringify([scope==='all'?'term':'other']))
  }
  await login('second')
  const two=store.ownerId('quark')
  await assert.rejects(second.records('[]'))
  const other=store.directoryHistory('quark','all')
  assert.equal(await other.records(),'')
  await other.records('[]')
  await store.select('quark',one)
  await assert.rejects(second.records())
  const restored=await setup(database)
  assert.equal(await restored.store.directoryHistory('quark','all').records(),'["term"]')
  assert.equal(await restored.store.directoryHistory('quark','private directory').records(),'["other"]')
  await restored.store.expire('quark')
  assert.equal(restored.store.directoryHistory('quark','all'),undefined)
  database.exec("CREATE TRIGGER fail_history BEFORE DELETE ON directory_history BEGIN SELECT RAISE(ABORT,'busy'); END;")
  await assert.rejects(restored.store.forget('quark',one))
  assert.equal(rows().length,3)
  database.exec('DROP TRIGGER fail_history')
  await restored.store.forget('quark',one)
  assert.deepEqual(rows().map(row=>row.owner),[two])
  await restored.store.clear()
  assert.deepEqual(rows(),[])
})

test('account removal deletes only its own playback positions in the same encrypted transaction',async t=>{
  const {login,store,database}=await setup()
  t.after(()=>database.close())
  await login('first')
  const one=store.ownerId('quark')
  await login('second')
  const two=store.ownerId('quark')
  const insert=database.prepare('INSERT INTO cloud_marks VALUES (?,?,?,?,?)')
  insert.run('quark',one,'a'.repeat(64),10,100)
  insert.run('quark',two,'b'.repeat(64),20,100)
  const owners=()=>database.prepare('SELECT owner FROM cloud_marks ORDER BY rowid').all().map(r=>r.owner)
  const active=store.watching('quark')
  await store.expire('quark')
  assert.equal(active(),false)
  await login('second','quark','renewed')
  assert.equal(store.ownerId('quark'),two)
  assert.deepEqual(owners(),[one,two])
  database.exec("CREATE TRIGGER fail_delete BEFORE DELETE ON cloud_marks BEGIN SELECT RAISE(ABORT,'busy'); END;")
  await assert.rejects(store.forget('quark',one))
  assert.deepEqual(owners(),[one,two])
  assert.equal((await store.list('quark')).length,2)
  database.exec('DROP TRIGGER fail_delete')
  await store.forget('quark',one)
  assert.deepEqual(owners(),[two])
  await store.clear()
  assert.deepEqual(owners(),[])
})

test('actual DriveLogin.check restores the same user after expiry, distinct cookies and a restart',async()=>{
  const s=await setup()
  assert.equal(s.store.ownerId('quark'),'')
  assert.equal(await s.webLogin('user-A','first'),true)
  const a=s.store.ownerId('quark')
  assert.match(a,/^[a-f0-9-]{36}$/)
  await s.store.rename('quark',a,'工作')
  const [favorite]=await s.FileFavorites.bind('quark').save([],file(),'复习')
  await s.store.expire('quark')
  assert.equal(s.store.ownerId('quark'),'')
  assert.equal(s.store.ownerTitle('quark',a),'工作')
  assert.equal(s.store.ownerTitle('uc',a),'')
  const r=await setup(s.database)
  assert.equal(await r.webLogin('user-B','other'),true)
  const b=r.store.ownerId('quark')
  assert.notEqual(a,b)
  assert.deepEqual(await r.FileFavorites.bind('quark').list(),[])
  assert.equal(await r.webLogin('user-A','fresh'),true)
  assert.equal(r.store.ownerId('quark'),a)
  assert.equal((await r.store.list('quark')).length,2)
  assert.deepEqual(await r.FileFavorites.bind('quark').list(),[favorite])
  assert.equal(r.store.ownerTitle('quark',a),'工作')
  assert.ok(r.state.calls.some(c=>c[1]==='pan.quark.cn' && c[2]==='/account/info'))
  assert.ok(r.state.calls.every(c=>c[0]==='GET' && c[4]===false))
  assert.doesNotMatch(s.database.prepare('SELECT state FROM sessions').get().state,/10000000000|synthetic-first/)
  await r.store.forget('quark',a)
  assert.equal(r.store.ownerId('quark'),'')
  assert.equal(r.store.ownerTitle('quark',a),'')
  assert.equal(r.store.ownerTitle('quark',b),'同名用户')
})

test('missing subject, browser changes and cross-provider IDs cannot silently reclaim a local collection',async()=>{
  const s=await setup()
  assert.equal(await s.webLogin('','first'),true)
  const original=s.store.ownerId('quark')
  await s.FileFavorites.bind('quark').save([],file(),'local note')
  await s.store.expire('quark')
  assert.equal(await s.webLogin('user-A','first'),true)
  const active=s.store.ownerId('quark')
  assert.notEqual(active,original)
  assert.deepEqual(await s.FileFavorites.bind('quark').list(),[])
  assert.equal(await s.webLogin('user-A','other','uc'),true)
  assert.notEqual(s.store.ownerId('uc'),active)
  assert.ok(s.state.calls.some(c=>c[1]==='drive.uc.cn' && c[2]==='/account/info'))
  s.state.afterIdentity=async()=>{s.state.cookie='__pus=changed; __puus=test'}
  assert.equal(await s.webLogin('user-B','late'),false)
  assert.equal(s.store.ownerId('quark'),active)
  assert.equal((await s.store.list('quark')).length,2)
  assert.equal(s.stored()[0].owner,original)
})

test('only an active isolated login may bind; favorite storage is separate and never invalidates a transport',async()=>{
  const {store,login,FileFavorites,stored,database}=await setup()
  assert.equal(FileFavorites.bind('quark'),undefined)
  assert.equal(FileFavorites.bind('github'),undefined)
  await store.prepareLogin()
  const request=store.begin({platform:'quark',access:'__pus=synthetic; __puus=temp',cookie:true})
  assert.equal(FileFavorites.bind('quark'),undefined)
  store.end(request)
  const shelf=await login('first')
  const session=store.active('quark')
  const before=database.prepare('SELECT state FROM sessions').get().state
  const [entry]=await shelf.save([folder()],file(),'class')
  assert.equal(entry.parent,'parent')
  assert.equal(entry.file.download,'')
  assert.equal(entry.file.grant,undefined)
  assert.equal(entry.path[0].thumbnail,undefined)
  assert.equal(shelf.find([entry],[folder()],file()).id,entry.id)
  assert.equal(store.valid(session),true)
  assert.equal(database.prepare('SELECT state FROM sessions').get().state,before)
  assert.equal(stored()[0].owner,(await store.list('quark'))[0].id)
  assert.doesNotMatch(JSON.stringify(stored()),/https?:|cookie|grant|__pus|private-|synthetic-|thumbnail|download|first/)
  const restored=await setup(database)
  assert.deepEqual(await restored.FileFavorites.bind('quark').list(),[entry])
})

test('rename, deduplication, fresh location checks and stale deletions protect the live directory',async()=>{
  const {login,FileFavorites}=await setup()
  const shelf=await login('first')
  const target=file()
  const [first]=await shelf.save([],target)
  assert.equal(first.parent,'0')
  const [again]=await shelf.save([],target,'note')
  assert.equal(first.id,again.id)
  assert.equal(shelf.locate(first,[target]),undefined)
  assert.equal(shelf.locate(again,[target]),target)
  for(const change of [{name:'new'},{folder:true},{bytes:122},{modified:9999},{id:'other'},{readOnly:true},{spaceId:'0'}]){
    assert.equal(shelf.locate(again,[{...target,...change}]),undefined)
  }
  assert.equal(shelf.locate(again,[target,target]),undefined)
  assert.equal(shelf.locate({...again,parent:'different'},[target]),undefined)
  const old=FileFavorites.bind('quark')
  await old.list()
  const [renamed]=await shelf.rename(again.id,'new name')
  assert.equal(renamed.note,'new name')
  await assert.rejects(old.rename(again.id,'lost update'))
  await assert.rejects(old.remove(again.id))
  const [savedFolder]=await shelf.save([folder('home')],folder())
  assert.equal(savedFolder.file.folder,true)
  assert.equal(savedFolder.parent,'home')
  assert.equal((await shelf.remove(renamed.id)).length,1)
  assert.deepEqual(await shelf.remove(savedFolder.id),[])
  await assert.rejects(shelf.rename(renamed.id,'late'))
})

test('switching, expiry, scoped logout and global sign-out never leak, revive or orphan stored locations',async()=>{
  const {store,login,FileFavorites,stored,database}=await setup()
  const first=await login('A')
  const [a]=await first.save([],file(),'personal A')
  const second=await login('B')
  assert.equal(first.valid(),false)
  assert.deepEqual(await second.list(),[])
  assert.equal(second.locate(a,[file()]),undefined)
  assert.equal(second.find([a],[],file()),undefined)
  await assert.rejects(first.list())
  await assert.rejects(second.remove(a.id))
  const [b]=await second.save([],file(),'personal B')
  const [one,two]=await store.list('quark')
  const selected=store.select('quark',one.id)
  const late=second.rename(b.id,'stale')
  await selected
  await assert.rejects(late)
  assert.equal(second.valid(),false)
  assert.equal(first.valid(),false)
  assert.deepEqual(await FileFavorites.bind('quark').list(),[a])
  await store.expire('quark')
  assert.equal(FileFavorites.bind('quark'),undefined)
  const reauthenticated=await login('A','quark','fresh')
  assert.deepEqual(await reauthenticated.list(),[a])
  await store.forget('quark',one.id)
  assert.deepEqual(stored().map(row=>row.owner),[two.id])
  await store.select('quark',two.id)
  assert.deepEqual(await FileFavorites.bind('quark').list(),[b])
  const other=await login('B','uc')
  assert.deepEqual(await other.list(),[])
  await other.save([],file(),'uc')
  assert.equal(stored().length,2)
  await store.clear()
  assert.equal(other.valid(),false)
  assert.deepEqual(stored(),[])
  assert.equal((await setup(database)).FileFavorites.bind('quark'),undefined)
})

test('read-only spaces, forged locations, secret-bearing fields and oversized notes are rejected; private roots stay distinct',async()=>{
  const {login,stored}=await setup()
  const shelf=await login('sample')
  for(const item of [{...folder(),space:true},{...file(),spaceId:'@family:1'},{...file(),readOnly:true},
    file('https://example.org/x'),file('../malformed'),file('@family:1:f:abc'),file('a','cookie=private')]){
    await assert.rejects(shelf.save([],item))
  }
  for(const path of [[file('other')],[folder('file')],[folder(),folder()],[{...folder(),readOnly:true}]]){
    await assert.rejects(shelf.save(path,file()))
  }
  for(const value of ['a'.repeat(81),'https://example.org/x?token=private','Bearer credentials']){
    await assert.rejects(shelf.save([],file(),value))
  }
  assert.deepEqual(stored(),[])
})

test('Aliyun resource, backup and writable album IDs must agree with every breadcrumb',async()=>{
  const {login,stored}=await setup()
  const shelf=await login('sample','aliyun')
  const space=id=>({...folder(id+':root'),space:true,spaceId:id+':root'})
  const dir=id=>({...folder(id+':folder'),spaceId:id+':root'})
  const item=id=>({...file(id+':file'),spaceId:id+':root'})
  await Promise.all(['one','two','album'].map(id=>shelf.save([space(id),dir(id)],item(id))))
  const entries=await shelf.list()
  assert.equal(entries.length,3)
  for(const id of ['one','two','album']){
    const row=shelf.find(entries,[space(id),dir(id)],item(id))
    assert.equal(row.parent,id+':folder')
    assert.equal(row.path[0].space,true)
    assert.equal(row.file.spaceId,id+':root')
    assert.equal(shelf.locate(row,[item(id)]).id,id+':file')
    assert.equal(shelf.locate(row,[{...item(id),spaceId:'unknown:root'}]),undefined)
    assert.equal(shelf.locate(row,[{...item(id),readOnly:true}]),undefined)
  }
  assert.equal(shelf.find(entries,[space('two'),dir('one')],item('one')),undefined)
  for(const [path,target] of [[[space('two')],item('one')],[[space('one'),dir('two')],item('one')],
    [[space('album')],{...item('album'),readOnly:true}],[[{...space('album'),readOnly:true}],item('album')],
    [[space('one')],space('one')],[[],{...space('one'),space:false}],[[dir('one'),space('one')],item('one')],
    [[],{...item('one'),spaceId:'other:root'}],[[],{...item('one'),spaceId:'@family:root'}]]){
    await assert.rejects(shelf.save(path,target))
  }
  // A one-drive account also has a valid flat view, without a space tile.
  const [flat]=await shelf.save([],item('one'))
  assert.equal(flat.parent,'0')
  assert.equal(stored().length,1)
})

test('failed purge rolls back the complete sign-out so account and favorites remain consistent after restart',async()=>{
  const {store,login,stored,database}=await setup()
  const shelf=await login('A')
  const [entry]=await shelf.save([],file())
  const [account]=await store.list('quark')
  database.exec("CREATE TRIGGER fail_delete BEFORE DELETE ON file_favorites BEGIN SELECT RAISE(ABORT, 'fixture'); END")
  await assert.rejects(store.forget('quark',account.id))
  await assert.rejects(store.clear())
  assert.equal(shelf.valid(),true)
  assert.equal(stored().length,1)
  const restored=await setup(database)
  assert.deepEqual(await restored.FileFavorites.bind('quark').list(),[entry])
})

test('Baidu resolves a fresh chain of fs IDs, detects path reuse and opens folders directly',async()=>{
  const s=await setup()
  const shelf=await s.login('member','baidu')
  const doc={id:'/docs',name:'docs',folder:true,bytes:0,grant:'120000000001',download:''}
  const sub={...doc,id:'/docs/sub',name:'sub',grant:'120000000002'}
  const leaf={...sub,id:'/docs/sub/test.txt',name:'test.txt',folder:false,bytes:14,grant:'120000000003'}
  const [saved]=await shelf.save([doc,sub],leaf)
  const stored=JSON.stringify(s.stored())
  assert.doesNotMatch(stored,/grant|12000000000[123]/)
  const calls=[]
  const byFolder=new Map([['0',[doc]],[doc.id,[sub]],[sub.id,[leaf]]])
  const list=async parent=>{calls.push(parent);return byFolder.get(parent).map(f=>({...f}))}
  const live=await shelf.open((await shelf.list())[0],list,()=>true)
  assert.deepEqual(calls,['0',doc.id,sub.id])
  assert.deepEqual(live.path.map(f=>f.grant),[doc.grant,sub.grant])
  assert.equal(live.focus.grant,leaf.grant)
  const [folder]=await shelf.save([doc],sub)
  calls.length=0
  const opened=await shelf.open(folder,list,()=>true)
  assert.deepEqual(opened.path.map(f=>f.id),[doc.id,sub.id])
  assert.deepEqual(opened.files,[leaf])
  assert.equal(opened.focus,undefined)
  calls.length=0
  byFolder.set('0',[{...doc,grant:'999'}])
  await assert.rejects(shelf.open(saved,list,()=>true),/移动|变化|重新收藏/)
  assert.deepEqual(calls,['0'])
  byFolder.set('0',[doc])
  byFolder.set(sub.id,[{...leaf,grant:'998'}])
  await assert.rejects(shelf.open(saved,list,()=>true),/移动|变化|重新收藏/)
  calls.length=0
  await assert.rejects(shelf.open(folder,list,()=>calls.length===0))
  assert.deepEqual(calls,['0'])
  await s.login('other','baidu')
  await assert.rejects(shelf.open(folder,list,()=>true))
  assert.deepEqual(calls,['0'])
})

test('favorites do not restore grants from disk and resolve an explicit drive space from its root',async()=>{
  const s=await setup()
  const shelf=await s.login('member','aliyun')
  const space={id:'one:root',spaceId:'one:root',name:'私人',folder:true,space:true,bytes:0,download:''}
  const leaf={id:'one:file',spaceId:'one:root',name:'test.bin',folder:false,bytes:99,grant:'old',download:''}
  const [saved]=await shelf.save([space],leaf)
  const calls=[]
  const live=await shelf.open(saved,async parent=>{
    calls.push(parent)
    return parent==='@spaces'?[space]:[{...leaf,grant:'fresh'}]
  },()=>true)
  assert.deepEqual(calls,['@spaces','one:root'])
  assert.equal(live.focus.grant,'fresh')
  assert.equal(saved.file.grant,undefined)
  await assert.rejects(shelf.open(saved,async()=>[{...space,readOnly:true}],()=>true))
})

test('123 bookmarks distinguish equal numeric file and folder IDs including ancestor IDs',async()=>{
  const {FileFavorites}=await setup()
  let raw='[]'
  const shelf=new FileFavorites('pan123',{valid:()=>true,records:async change=>{
    if(change)raw=change(raw)
    return raw
  }})
  const dir=folder('123')
  const leaf=file('123')
  const [saved]=await shelf.save([dir],leaf)
  const opened=await shelf.open(saved,async parent=>parent==='0'?[dir,leaf]:[leaf],()=>true)
  assert.equal(opened.focus,leaf)
  assert.equal(shelf.locate(saved,[dir,leaf]),leaf)
  assert.equal(shelf.locate(saved,[dir,leaf,leaf]),undefined)
  await assert.rejects(shelf.save([dir,dir],leaf))
})

test('legacy Baidu favorites reveal a live row without silently entering a replaced folder',async()=>{
  const {FileFavorites}=await setup()
  const root={id:'/docs',name:'docs',folder:true,bytes:0,grant:'201',download:''}
  const sub={...root,id:'/docs/sub',name:'sub',grant:'202'}
  const plain=f=>({...f,grant:undefined})
  const raw=JSON.stringify([{id:randomUUID(),path:[plain(root)],file:plain(sub),note:'',createdAt:1}])
  const shelf=new FileFavorites('baidu',{valid:()=>true,records:async()=>raw})
  const [saved]=await shelf.list()
  const opened=await shelf.open(saved,async parent=>parent==='0'?[root]:[sub],()=>true)
  assert.deepEqual(opened.path,[root])
  assert.equal(opened.focus,sub)
})

test('real account records persist categories, local titles and filters without sharing folder state with other accounts',async()=>{
  const {login,FileFavorites,database,stored,visibleFavorites}=await setup()
  const shelf=await login('A')
  await shelf.organize({kind:'create',name:'  工作  '})
  const [{id:work}]=shelf.folders()
  for(const name of [' ', '工作','a'.repeat(81),'https://ex.invalid','a\nb','token=secret']) {
    await assert.rejects(shelf.organize({kind:'create',name}))
  }
  const [one]=await shelf.save([folder()],file('1','笔记.pdf'),'英文 Lesson',work)
  const [two]=await shelf.save([],file('2','旅行.jpg'))
  let rows=await shelf.organize({kind:'rename',id:work,name:'TEAM'})
  assert.equal(shelf.folders()[0].name,'TEAM')
  await assert.rejects(shelf.organize({kind:'create',name:'teaM'}))
  const visible=(filter,query)=>visibleFavorites(rows,shelf.folders(),filter,query,'夸克网盘').map(r=>r.id)
  assert.deepEqual(visible('*','team'),[one.id])
  assert.deepEqual(visible('*','LESSON'),[one.id])
  assert.deepEqual(visible(work,'笔记'),[one.id])
  assert.deepEqual(visible(work,'Folder'),[one.id])
  assert.deepEqual(visible('',''),[two.id])
  assert.deepEqual(visible('*','夸克'),[two.id,one.id])
  assert.deepEqual(visible('absent',''),[])
  rows=await shelf.organize({kind:'edit',id:two.id,name:'出游',folderId:work})
  assert.equal(rows[0].file.name,'旅行.jpg')
  assert.deepEqual(visible(work,'出游'),[two.id])
  const restored=await setup(database)
  const now=restored.FileFavorites.bind('quark')
  assert.deepEqual(await now.list(),rows)
  assert.deepEqual(now.folders(),shelf.folders())
  const old=FileFavorites.bind('quark')
  await old.list()
  rows=await shelf.organize({kind:'delete',id:work})
  assert.deepEqual(visible('',''),[two.id,one.id])
  assert.equal(shelf.folders().length,0)
  assert.equal(rows.find(r=>r.id===two.id).note,'出游')
  await assert.rejects(shelf.organize({kind:'edit',id:one.id,name:'lost',folderId:work}))
  await assert.rejects(old.organize({kind:'rename',id:work,name:'stale'}))
  await shelf.organize({kind:'create',name:'personal'})
  const b=await login('B')
  assert.deepEqual(await b.list(),[])
  assert.deepEqual(b.folders(),[])
  await assert.rejects(shelf.organize({kind:'create',name:'stale'}))
  assert.deepEqual(shelf.folders(),[])
  assert.doesNotMatch(JSON.stringify(stored()),/https?:|private-grant|secret-cookie|stale|lost|download|TEAM/)
})

test('sorting, pinning, manual moves in a filtered list and recent-use history survive a restart', async()=>{
  const {login,database,moveFavorite}=await setup()
  const s=await login('first')
  for(const i of [10,2,3,1]) await s.save([],file('k'+i,'Part '+i))
  const rows=await s.list()
  const ids=list=>list.map(r=>r.id)
  const labels=list=>list.map(r=>r.file.id)
  const [a,b,c,d]=ids(rows)
  assert.deepEqual(labels(rows),['k1','k3','k2','k10'])
  let out=await s.organize({kind:'sort',sort:'name'})
  assert.deepEqual(ids(out),[a,c,b,d])
  out=await s.organize({kind:'pin',id:d,pinned:true})
  assert.deepEqual(ids(out),[d,a,c,b])
  assert.deepEqual(ids(moveFavorite(out,0,3)),[d,a,c,b])
  assert.deepEqual(ids(moveFavorite(out,3,0)),[d,b,a,c])
  out=await s.organize({kind:'reorder',ids:[b,a]})
  assert.deepEqual(ids(out),[d,b,c,a])
  assert.equal(s.sort(),'manual')
  for(const requested of [[a,a],[a,'missing'],[a,d],[]]) {
    await assert.rejects(s.organize({kind:'reorder',ids:requested}))
  }
  assert.deepEqual(await s.list(),out)
  await s.opened(c)
  await s.opened(a)
  out=await s.organize({kind:'sort',sort:'recent'})
  assert.deepEqual(ids(out),[d,a,c,b])
  assert.ok(out[1].lastOpenedAt>out[2].lastOpenedAt)
  const restored=await setup(database)
  const opened=restored.FileFavorites.bind('quark')
  assert.deepEqual(await opened.list(),out)
  assert.equal(opened.sort(),'recent')
  await opened.organize({kind:'pin',id:d,pinned:false})
  out=await opened.organize({kind:'sort',sort:'manual'})
  assert.deepEqual(ids(out),[d,b,c,a])
  await opened.remove(a)
  await assert.rejects(opened.opened(a))
  assert.deepEqual(ids(await opened.list()),[d,b,c])
})

test('legacy arrays migrate on first edit, keep Baidu digests, and never silently replace unreadable records',async()=>{
  const {FileFavorites}=await setup()
  let raw='[]'
  const scope={valid:()=>true,records:async change=>{if(change)raw=change(raw);return raw}}
  const shelf=new FileFavorites('baidu',scope)
  const target={...file('/docs/note'),grant:'72300001'}
  const root={...folder('/docs'),grant:'72300000'}
  const [saved]=await shelf.save([root],target)
  raw=JSON.stringify([saved])
  const legacy=raw
  const old=new FileFavorites('baidu',scope)
  assert.deepEqual(await old.list(),[saved])
  assert.equal(raw,legacy)
  await old.organize({kind:'create',name:'进度'})
  const [folderInfo]=old.folders()
  await old.organize({kind:'edit',id:saved.id,name:'书签',folderId:folderInfo.id})
  const [pinned]=await old.organize({kind:'pin',id:saved.id,pinned:true})
  assert.deepEqual(pinned.identities,saved.identities)
  assert.equal(old.locate(pinned,[{...target,grant:'72300002'}]),undefined)
  assert.equal(old.locate(pinned,[target]),target)
  assert.doesNotMatch(raw,/7230000|private|secret|thumbnail|download/)
  const broken=JSON.parse(raw)
  broken.folders.push({...broken.folders[0]})
  raw=JSON.stringify(broken)
  const corrupt=raw
  await assert.rejects(old.list())
  await assert.rejects(old.save([root],target))
  assert.equal(raw,corrupt)
})

const sharedLink=(id='one')=>({platform:'quark',url:'https://pan.quark.cn/s/'+id,name:'分享',label:'夸克网盘',code:'p4ss'})
test('shared files reopen under the same link and verified owner without retaining old grants or identifiers',async t=>{
  const {database,store,login,FileFavorites}=await setup()
  t.after(()=>database.close())
  await login('first')
  const first=store.ownerId('quark')
  const saved=FileFavorites.bindShare(sharedLink(),'root-a')
  await saved.list()
  const parent=folder('folder-raw-id'), item=file('file-raw-id')
  const [row]=await saved.save([parent],item,'复习')
  assert.equal(saved.find([row],[parent],item)?.id,row.id)
  assert.deepEqual(await FileFavorites.bindShare(sharedLink('two'),'root-b').list(),[])
  const payload=database.prepare('SELECT * FROM shared_favorites').get()
  assert.equal(payload.owner,first)
  assert.equal(payload.address,sharedLink().url)
  assert.equal(payload.code,'p4ss')
  assert.doesNotMatch(JSON.stringify(payload),/private-grant|folder-raw-id|file-raw-id|secret-cookie|signed|preview/)
  assert.equal((await FileFavorites.bind('quark').list()).length,0)
  const [entry]=await FileFavorites.shared()
  assert.equal(entry.note,'复习')
  assert.equal(entry.name,item.name)
  assert.equal((await entry.open()).code,'p4ss')
  assert.doesNotMatch(JSON.stringify(entry),/p4ss|https|file-raw-id|folder-raw-id/)
  const calls=[]
  const fresh={...item,grant:'new'}
  const landing=await saved.open(row,async(id,parents)=>{
    calls.push([id,parents.map(d=>d.id)])
    return id===''?[parent]:[fresh]
  },()=>true)
  assert.deepEqual(calls,[['',[]],[parent.id,[parent.id]]])
  assert.equal(landing.focus.grant,'new')
  const rebound=FileFavorites.bindShare(sharedLink(),'replaced-root')
  const [old]=await rebound.list()
  await assert.rejects(rebound.open(old,async id=>id?[fresh]:[parent],()=>true))
  await assert.rejects(saved.open(row,async id=>id?[{...fresh,bytes:789}]:[parent],()=>true))
  await assert.rejects(saved.open(row,async id=>id?[fresh,fresh]:[parent],()=>true))
  await login('second')
  assert.equal(entry.valid(),false)
  await assert.rejects(entry.open())
  await assert.rejects(entry.remove())
  assert.deepEqual(await FileFavorites.shared(),[])
  await FileFavorites.bindShare(sharedLink(),'root-a').save([],item)
  await store.forget('quark',first)
  assert.equal(database.prepare('SELECT count(*) FROM shared_favorites').get()['count(*)'],1)
  const [current]=await FileFavorites.shared()
  await current.remove()
  assert.equal(database.prepare('SELECT count(*) FROM shared_favorites').get()['count(*)'],0)
  await assert.rejects(current.open())
})

test('guest share folders use real directory IDs and late home actions cannot select a replacement',async t=>{
  const {database,FileFavorites,store}=await setup()
  t.after(()=>database.close())
  assert.equal(FileFavorites.bindShare({...sharedLink(),url:sharedLink().url+'?token=not-a-location'},'root'),undefined)
  const shelf=FileFavorites.bindShare(sharedLink(),'root-a')
  const root=folder('first')
  const [saved]=await shelf.save([],root)
  const [home]=await FileFavorites.shared()
  const calls=[]
  const landing=await shelf.open(saved,async(id,parents)=>{
    calls.push([id,parents.map(d=>d.id)])
    return id===''?[root]:[file()]
  },()=>true)
  assert.deepEqual(calls,[['',[]],['first',['first']]])
  assert.equal(landing.path[0].id,'first')
  assert.equal(landing.files.length,1)
  await shelf.save([],file())
  await assert.rejects(home.remove())
  assert.equal((await FileFavorites.shared()).length,2)
  await store.clear()
  assert.equal((await FileFavorites.shared()).length,0)
})

test('an Aliyun favorite survives the switch between implicit and explicit roots without duplicating it',async t=>{
  const {login,database}=await setup()
  t.after(()=>database.close())
  const shelf=await login('first','aliyun')
  const space={...folder('one:root'),space:true,spaceId:'one:root'}
  const child={...folder('one:directory'),spaceId:space.id}
  const leaf={...file('one:document'),spaceId:space.id}
  const [row]=await shelf.save([child],leaf)
  const calls=[]
  const opened=await shelf.open(row,async parent=>{
    calls.push(parent)
    return parent==='@spaces'?[space]:parent===space.id?[child]:[leaf]
  },()=>true)
  assert.deepEqual(calls,['@spaces','one:root','one:directory'])
  assert.deepEqual(opened.path.map(d=>d.id),[space.id,child.id])
  const rows=await shelf.save([space,child],leaf)
  assert.equal(rows.length,1)
  assert.equal(shelf.find(rows,[child],leaf)?.id,row.id)
  await assert.rejects(shelf.open(rows[0],async()=>[{...space,readOnly:true}],()=>true))
})

test('family favorites are read-only references to a reissued space and cannot fall back to personal IDs',async t=>{
  const {login,database}=await setup()
  t.after(()=>database.close())
  for(const platform of ['tianyi','wopan','c139']){
    const shelf=await login('first',platform)
    const root='@'+platform+':f-1'
    const space={...folder(root),spaceId:root,space:true,readOnly:true}
    const child={...folder(root+':d:dir'),spaceId:root,readOnly:true}
    const leaf={...file(root+':f:file'),spaceId:root,readOnly:true}
    const [row]=await shelf.save([space,child],leaf)
    assert.equal(row.file.readOnly,true)
    const hits=[]
    const walk=async id=>{
      hits.push(id)
      return id==='@spaces'?[space]:id===space.id?[child]:[leaf]
    }
    const landing=await shelf.open(row,walk,()=>true)
    assert.deepEqual(hits,['@spaces',root,child.id])
    assert.equal(landing.focus,leaf)
    assert.equal(shelf.find([row],[space,child],leaf).id,row.id)
    assert.equal(shelf.locate(row,[{...leaf,readOnly:false}]),undefined)
    assert.equal(shelf.locate(row,[{...leaf,spaceId:root+'wrong'}]),undefined)
    await assert.rejects(shelf.open(row,async()=>[],()=>true))
    await assert.rejects(shelf.open(row,async()=>[{...space,readOnly:false}],()=>true))
    await assert.rejects(shelf.save([child],leaf))
    await assert.rejects(shelf.save([],leaf))
    await assert.rejects(shelf.save([space],{...leaf,id:root+':d:file'}))
    await assert.rejects(shelf.save([space],{...leaf,spaceId:root+'other'}))
    await assert.rejects(shelf.save([space],{...leaf,id:'file',readOnly:false}))
  }
})

test('the native share panel opens a home bookmark with fresh grants and never replaces a newer directory',async t=>{
  const {database,FileFavorites}=await setup()
  t.after(()=>database.close())
  const link=sharedLink()
  const folderRow=folder('folder-a'), leaf=file('document')
  const shelf=FileFavorites.bindShare(link,'same-id')
  await shelf.save([folderRow],leaf)
  const [home]=await FileFavorites.shared()
  const cloud=readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets',import.meta.url),'utf8')
  const methods=['bindFavorites','clearFavorites','showFavoriteRows','locateFavorite','favoriteOpened',
    'savedKeys','favoriteLocation','hitFavorite','readOnly'].map(name=>{
    const head=cloud.search(new RegExp('^  private (?:async )?'+name+'\\(','m'))
    assert.notEqual(head,-1,name)
    return cloud.slice(head,cloud.indexOf('\n  }',head)+4)
  })
  let problem=''
  const trips=[],closed=[]
  class Session{
    constructor(){this.shareId='same-id'}
    usesAccount(){return false}
    cancel(){closed.push(this)}
    async list(id,path){
      trips.push([id,path.map(f=>f.id)])
      if(!id && problem==='replaced')this.shareId='other'
      if(id && problem==='moved')panel.driveRead++
      if(id && problem==='login'){this.loginRequired=true;throw new Error('登录已过期')}
      return id?[{...leaf,grant:'new-grant'}]:[folderRow]
    }
  }
  const Model=new Function('FileFavorites','ShareSession','changeDirection','DriveLogin',
    stripTypeScriptTypes('class Model {\n'+methods.join('\n')+'\n}',{mode:'transform'})+'\nreturn Model')(FileFavorites,Session,()=>0,{expired:e=>e.message==='登录已过期'})
  const previous=new Session(),panel=Object.assign(new Model(),{drive:false,stack:[],link:await home.open(),
    session:previous,sharedTarget:home.id,canSaveShare:()=>true,fastShare:()=>false,listingCurrent:()=>true,
    driveRead:5,history:{clear(){}},setDirection(){},clearSelection(){},reveal(row){this.focus=row},
    failure(e){this.error=e.message},toast(message){this.toastText=message}})
  await panel.bindFavorites()
  assert.equal(panel.favoritesReady,true)
  assert.deepEqual(trips,[['',[]],[folderRow.id,[folderRow.id]]])
  assert.equal(panel.focus.grant,'new-grant')
  assert.equal(panel.hitFavorite(panel.stack,leaf),'取消收藏')
  assert.deepEqual(panel.savedKeys(),['f:document'])
  assert.deepEqual(closed,[previous])
  const live=panel.session
  problem='login'
  const requested=[]
  panel.nativeDrive=()=>true
  panel.requestLogin=(...args)=>requested.push(args)
  await panel.locateFavorite(home.id,true)
  assert.deepEqual(requested,[[[],undefined,true,[],[],{bookmark:home.id}]])
  await panel.locateFavorite(home.id,true,true)
  assert.equal(requested.length,1)
  assert.equal(panel.session,live)
  assert.equal(panel.error,'登录已过期')
  for(problem of ['replaced','moved']){
    panel.sheetVisible=false
    panel.busy=false
    panel.focus=undefined
    await panel.locateFavorite(home.id,true)
    assert.equal(panel.focus,undefined)
    assert.equal(panel.session,live)
    assert.equal(closed.includes(live),false)
  }
})

test('Baidu share folder bookmarks check fs IDs on every component before reading children',async t=>{
  const {database,FileFavorites}=await setup()
  t.after(()=>database.close())
  const link={...sharedLink(),platform:'baidu',label:'百度网盘',url:'https://pan.baidu.com/s/1abcdEfghij'}
  const shelf=FileFavorites.bindShare(link,'root')
  const dir={...folder('/Folder'),grant:'123456789012345678'}
  const swapped={...dir,grant:'223456789012345678'}
  const [saved]=await shelf.save([],dir)
  assert.equal(shelf.locate(saved,[swapped]),undefined)
  assert.deepEqual(shelf.sharedKeys([saved],[],[swapped]),[])
  assert.equal(shelf.locate(saved,[dir]),dir)
  const child={...file('789','Study.pdf'),grant:undefined}
  await shelf.save([dir],child)
  const [record]=await FileFavorites.bindShare(link,'root').list().then(rows=>rows.filter(r=>!r.file.folder))
  const calls=[]
  const list=async parent=>{calls.push(parent);return parent?[child]:[swapped]}
  await assert.rejects(shelf.open(saved,list,()=>true),/移动或变化/)
  await assert.rejects(shelf.open(record,list,()=>true),/移动或变化/)
  assert.deepEqual(calls,['',''])
  assert.equal((await shelf.open(record,async parent=>parent?[child]:[dir],()=>true)).focus,child)
  assert.ok(!database.prepare('SELECT items FROM shared_favorites').get().items.includes(dir.grant))
  for(const grant of [undefined,'0','bad']) await assert.rejects(shelf.save([],{...dir,grant}))
})

test('the last share removal clears its address and code even when categories remain',async t=>{
  const {database,FileFavorites}=await setup()
  t.after(()=>database.close())
  const shelf=FileFavorites.bindShare(sharedLink(),'root')
  const stored=()=>database.prepare('SELECT address,code FROM shared_favorites').get()
  await shelf.organize({kind:'create',name:'备忘'})
  assert.equal(stored().address,'')
  await shelf.save([],file())
  assert.equal(stored().code,sharedLink().code)
  const [home]=await FileFavorites.shared()
  await home.remove()
  assert.equal(stored().address,'')
  assert.equal(stored().code,'')
  const rebound=FileFavorites.bindShare(sharedLink(),'root')
  assert.deepEqual(await rebound.list(),[])
  assert.equal(rebound.folders()[0].name,'备忘')
  await rebound.save([],file())
  assert.equal((await (await FileFavorites.shared())[0].open()).code,sharedLink().code)
})

test('a damaged share is isolated without erasing it or hiding other bookmarks',async t=>{
  const {database,FileFavorites}=await setup()
  t.after(()=>database.close())
  for(const id of ['good','broken'])await FileFavorites.bindShare(sharedLink(id),'root').save([],file(id,id))
  database.prepare("UPDATE shared_favorites SET items='not-json' WHERE address=?").run(sharedLink('broken').url)
  let unreadable=0
  const visible=await FileFavorites.shared(()=>{unreadable++})
  assert.equal(unreadable,1)
  assert.deepEqual(visible.map(row=>row.name),['good'])
  assert.equal(database.prepare("SELECT count(*) n FROM shared_favorites WHERE items='not-json'").get().n,1)
})

test('Tianyi and Wopan share bookmarks survive a runtime restart but cannot follow a changed short-link identity',async t=>{
  const {database,FileFavorites}=await setup()
  t.after(()=>database.close())
  for(const [platform,url] of [['tianyi','https://cloud.189.cn/t/abc123'],['wopan','https://pan.wo.cn/?shareId=ABC']]){
    const link={...sharedLink(),platform,url,code:''}
    const dir={...folder('123'),contentRevision:'process1',bookmarkRevision:'a'.repeat(64)}
    const item={...file('35'),contentRevision:'process1',bookmarkRevision:'b'.repeat(64)}
    const again=FileFavorites.bindShare(link,'root')
    assert.ok(again,platform)
    await again.save([dir],item)
    const shelf=FileFavorites.bindShare(link,'root')
    const [saved]=await shelf.list()
    const live={...item,contentRevision:'process2'}
    const parent={...dir,contentRevision:'process2'}
    assert.equal((await shelf.open(saved,async id=>id?[live]:[parent],()=>true)).focus,live)
    await assert.rejects(shelf.open(saved,async id=>id?[live]:[{...parent,bookmarkRevision:'c'.repeat(64)}],()=>true))
    assert.equal(shelf.locate(saved,[{...live,bookmarkRevision:'c'.repeat(64)}]),undefined)
    assert.equal(shelf.locate(saved,[{...live,bookmarkRevision:undefined}]),undefined)
  }
})

// Exercise the two real entry points, panel state and callbacks without an
// ArkUI host or any network. The same in-memory account database backs both.
function favoriteHome(FileFavorites,tab=0){
  const read=path=>readFileSync(new URL('../entry/src/main/ets/'+path,import.meta.url),'utf8')
  const source=read('pages/Index.ets')
  const page=['showFiles','librarySheetLimit','sharedFavorites','openShared','open','go','drive','switchTab','onBackPress'].map(name=>{
    const start=source.search(new RegExp('^  (?:private )?(?:async )?'+name+'\\(','m'))
    assert.notEqual(start,-1,name)
    return source.slice(start,source.indexOf('\n  }',start)+4)
  })
  const body=[read('core/Providers.ts'),read('core/Links.ts'),read('cloud/Capabilities.ts'),read('cloud/DirectoryRows.ets'),
    read('cloud/SharedFavoritesPanel.ets').split('  @Builder')[0]
      .replace(/@Component\s+export struct SharedFavoritesPanel/,'class Panel').replace(/@(State|Prop) /g,''),
    '}', 'class Index {',...page,'}'].join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
  const routes=[],messages=[],copies=[]
  let bindings
  const {Panel,Index}=new Function('FileFavorites','SharedFavoritesPanel','canList','$r',
    stripTypeScriptTypes(body,{mode:'transform'})+'\nreturn {Panel,Index}')(
    FileFavorites,args=>{bindings=args},()=>true,key=>key)
  const toast=message=>messages.push(message)
  const index=Object.assign(new Index(),{tab,page:'',mediaUrl:'',raw:'',openRevision:0,remember:true,history:[],
    screenHeight:780,edgeTop:24,edgeBottom:12,
    routes:{getAllPathName:()=>routes.slice(),pushPathByName:key=>routes.push(key),size:()=>routes.length},
    stopCommand(){},toast,copy:(title,local)=>copies.push([title,local]),
    parsedCommand:{matches:()=>true}})
  index.showFiles()
  index.sharedFavorites()
  const panel=Object.assign(new Panel(),bindings,{
    getUIContext:()=>({getPromptAction:()=>({showToast:e=>toast(e.message)}),showAlertDialog:o=>{panel.dialog=o}})
  })
  panel.aboutToAppear()
  return {panel,index,routes,messages,copies}
}
const homeTick=()=>new Promise(done=>setImmediate(done))

test('shared favorites resize on rotation, keep a small editor, and ignore late page callbacks', async t=>{
  const {login,FileFavorites,database}=await setup()
  t.after(()=>database.close())
  const shelf=await login('first')
  await shelf.save([],file())
  const {panel,index}=favoriteHome(FileFavorites)
  await homeTick()
  assert.equal(panel.limit,712)
  assert.equal(panel.bodyLimit(),632)
  panel.organize(panel.shown[0])
  const round=panel.revision
  const short=panel.editorBounds()
  assert.ok(short.minHeight>0 && short.minHeight===short.maxHeight && short.maxHeight<300)
  panel.editorRows=Array(30).fill(panel.editorRows[0])
  assert.equal(panel.editorBounds().maxHeight,panel.limit)
  index.screenHeight=360
  panel.limit=index.librarySheetLimit()
  assert.equal(panel.bodyLimit(),212)
  assert.equal(panel.editorBounds().maxHeight,292)
  panel.browseEditor(round,false)
  assert.equal(panel.editorBounds().minHeight,0)
  assert.equal(panel.editorBounds().maxHeight,undefined)
  panel.browseEditor(round,true)
  assert.equal(panel.editorBounds().maxHeight,292)
  panel.leaveEditor()
  await homeTick()
  panel.organize(panel.shown[0])
  panel.browseEditor(round,false)
  assert.deepEqual(panel.editorBounds(),short)
  panel.aboutToDisappear()
})

test('home file favorites find names, locations, providers and categories without fetching a share code',async t=>{
  const {login,FileFavorites,database,store}=await setup()
  t.after(()=>database.close())
  const personal=await login('first')
  const share=FileFavorites.bindShare(sharedLink(),'root')
  const second=await login('second','aliyun')
  for(const shelf of [personal,share]){
    await shelf.organize({kind:'create',name:'课程'})
    await shelf.save([folder()],file(),shelf===share?'分享备注':'个人备注',shelf.folders()[0].id)
  }
  await second.save([],{...file('one:file','other.PDF'),spaceId:'one:root'})
  const original=store.sharedScope
  let locations=0
  store.sharedScope=(...args)=>{
    const scope=original(...args)
    const location=scope.location
    scope.location=()=>{locations++;return location()}
    return scope
  }
  const {panel,index,routes}=favoriteHome(FileFavorites)
  await homeTick()
  assert.equal(panel.total,3)
  assert.equal(panel.categories.totalCount(),1)
  assert.doesNotMatch(JSON.stringify(panel.items),/p4ss|https|secret-cookie|private-grant|signed|__pus|synthetic-|file-raw-id/)
  for(const [term,n] of [[' STUDY ',2],['folder',2],['课程',2],['阿里云盘',1],['分享备注',1],['p4ss',0],['https',0],['',3]]){
    panel.query=term
    panel.filter()
    assert.equal(panel.total,n,term)
  }
  panel.choosing=true
  panel.chooseCategory('课程')
  assert.equal(panel.total,2)
  const old=panel.shown.find(item=>item.personal)
  panel.chooseSource(2)
  assert.equal(panel.total,1)
  await panel.remove(old)
  assert.equal((await personal.list()).length,1)
  assert.equal(locations,0)
  const item=panel.shown[0]
  panel.use(item)
  panel.aboutToDisappear()
  await index.openShared()
  assert.equal(locations,1)
  assert.deepEqual(routes,['cloud'])
  assert.equal(index.selected.code,sharedLink().code)
  assert.equal(index.sharedTarget,item.id)
  assert.equal(index.personalTarget,'')
  assert.equal(index.openingCommand,undefined)
  assert.deepEqual(index.history,[])
})

test('personal home selection survives sheet destruction but never a switch back to the same account',async t=>{
  const {login,FileFavorites,database,store}=await setup()
  t.after(()=>database.close())
  const shelf=await login('first')
  const active=store.ownerId('quark')
  const [saved]=await shelf.save([],file())
  const {panel,index,routes}=favoriteHome(FileFavorites,3)
  await homeTick()
  const item=panel.shown[0]
  panel.use(item)
  panel.aboutToDisappear()
  await index.openShared()
  assert.deepEqual(routes,['cloud'])
  assert.equal(index.personal,true)
  assert.equal(index.selected.platform,'quark')
  assert.equal(index.sharedTarget,'')
  assert.equal(index.personalTarget,saved.id)
  assert.equal(index.favoriteValid(),true)
  await login('second')
  assert.equal(index.favoriteValid(),false)
  assert.equal((await FileFavorites.all()).length,0)
  await store.select('quark',active)
  assert.equal(index.favoriteValid(),false)
  await assert.rejects(item.open())
  await assert.rejects(item.remove())
  assert.equal((await FileFavorites.all()).length,1)
  await store.expire('quark')
  assert.deepEqual(await FileFavorites.all(),[])
})

test('home organizing, stale editor callbacks and confirmed removal stay confined to their original collection',async t=>{
  const {login,FileFavorites,database}=await setup()
  t.after(()=>database.close())
  const personal=await login('first')
  const share=FileFavorites.bindShare(sharedLink(),'root')
  await personal.save([],file())
  await share.save([],file())
  const {panel,index,copies}=favoriteHome(FileFavorites)
  await homeTick()
  const old=panel.shown.find(row=>row.personal)
  panel.organize(old)
  const round=panel.revision
  assert.ok(await panel.update(round,{kind:'create',name:'课程'}))
  assert.ok(await panel.update(round,{kind:'edit',id:old.id,folderId:panel.editorFolders[0].id,name:'新备注'}))
  panel.locate(round,old.id,true)
  assert.deepEqual(copies,[['新备注',true]])
  assert.equal(index.onBackPress(),true)
  await homeTick()
  assert.equal(panel.editing,'')
  const other=panel.shown.find(row=>!row.personal)
  panel.organize(other)
  assert.equal(await panel.update(round,{kind:'remove',id:other.id}),false)
  assert.ok(await panel.update(panel.revision,{kind:'pin',id:other.id,pinned:true}))
  assert.equal((await share.list())[0].pinned,true)
  assert.equal((await personal.list())[0].note,'新备注')
  await assert.rejects(other.open())
  panel.leaveEditor()
  await homeTick()
  const pinned=panel.shown[0]
  assert.equal(pinned.personal,false)
  assert.equal((await pinned.open()).code,sharedLink().code)
  panel.confirmRemoval(pinned)
  panel.dialog.primaryButton.action()
  assert.equal((await FileFavorites.all()).length,2)
  panel.confirmRemoval(pinned)
  const confirm=panel.dialog.secondaryButton.action
  confirm()
  confirm()
  await homeTick()
  assert.equal(panel.total,1)
  assert.equal(panel.shown[0].category,'课程')
  assert.equal(database.prepare('SELECT COUNT(*) n FROM shared_favorites').get().n,0)
})

test('late reads, a changed collection and damaged local data do not redirect or erase other favorites',async t=>{
  const {login,FileFavorites,database}=await setup()
  t.after(()=>database.close())
  const shelf=await login('first')
  const [saved]=await shelf.save([],file())
  const share=FileFavorites.bindShare(sharedLink(),'root')
  await share.save([],file())
  const {index,routes,panel}=favoriteHome(FileFavorites)
  await homeTick()
  const prior=panel.shown.find(row=>row.personal)
  panel.use(prior)
  const pending=index.openShared()
  index.switchTab(3)
  index.switchTab(0)
  await pending
  assert.deepEqual(routes,[])
  await shelf.rename(saved.id,'改名')
  await assert.rejects(prior.open())
  await assert.rejects(prior.remove())
  await assert.rejects(prior.organize().change({kind:'remove',id:prior.id}))
  assert.equal((await shelf.list())[0].note,'改名')
  database.exec("UPDATE file_favorites SET items='not-json'")
  await panel.load()
  assert.equal(panel.total,1)
  assert.equal(panel.shown[0].personal,false)
  assert.equal(panel.expired,true)
  assert.equal(database.prepare('SELECT items FROM file_favorites').get().items,'not-json')
  const release=panel.load()
  panel.aboutToDisappear()
  await release
  assert.deepEqual(panel.items,[])
})

test('an account switch between personal and shared reads requires refresh before showing the next account',async t=>{
  const {login,FileFavorites,database,store}=await setup()
  t.after(()=>database.close())
  const first=await login('first')
  const a=store.ownerId('quark')
  await first.save([],file())
  const second=await login('second')
  const b=store.ownerId('quark')
  await second.save([],file())
  await FileFavorites.bindShare(sharedLink(),'root').save([],file())
  await store.select('quark',a)
  const read=store.sharedShelves
  store.sharedShelves=async()=>{
    store.sharedShelves=read
    await store.select('quark',b)
    return read()
  }
  const {panel}=favoriteHome(FileFavorites)
  await homeTick()
  assert.equal(panel.total,0)
  assert.ok(panel.failed || panel.expired)
  await panel.load()
  assert.equal(panel.total,2)
  assert.equal(panel.failed,false)
  assert.equal(panel.expired,false)
})

async function revisit(t,mode){
  const {login,FileFavorites,database,store}=await setup()
  t.after(()=>database.close())
  if(mode==='switch')await login('other')
  const shelf=await login('first')
  const auth=store.active('quark')
  const owner=store.ownerId('quark')
  const [saved]=await shelf.save([folder()],file())
  const {index,panel}=favoriteHome(FileFavorites)
  await homeTick()
  const entry=panel.shown[0]
  panel.use(entry)
  panel.aboutToDisappear()
  await index.openShared()
  const source=readFileSync(new URL('../entry/src/main/ets/cloud/CloudPanel.ets',import.meta.url),'utf8')
  const methods=['loadDrive','bindFavorites','clearFavorites','showFavoriteRows','locateFavorite','favoriteOpened',
    'watchLogin','loginContext','showWeb','failure','expired','clearSelection','parent','stopSearch','finishVisit','closeSheet'].map(name=>{
    const start=source.search(new RegExp('^  private (?:async )?'+name+'\\(','m'))
    assert.notEqual(start,-1,name)
    return source.slice(start,source.indexOf('\n  }',start)+4)
  })
  let accept
  class Watch {
    static expired=error=>error.message==='expired'
    start(_platform,action){accept=action}
  }
  const Panel=new Function('AccountStore','FileFavorites','DriveLogin','Presence','webview','providers','hostOf',
    'loginUrl','needsPage','changeDirection',
    stripTypeScriptTypes('class Panel {\n'+methods.join('\n')+'\n}',{mode:'transform'})+'\nreturn Panel')(
    store,FileFavorites,Watch,{}, {WebviewController:class{}},[{id:'quark'}],()=>'',()=>'',()=>false,()=>1)
  const trips=[],shown=[],messages=[]
  const account={close(){},async list(id){
    if(mode==='root'||id!=='0')throw Error('expired')
    return [folder()]
  }}
  const view=Object.assign(new Panel(),{personal:true,drive:true,account,personalTarget:index.personalTarget,
    favoriteValid:index.favoriteValid,favoriteMatches:index.favoriteMatches,listingCurrent:store.watching('quark'),
    stack:[],items:[],info:'ready',link:index.selected,domain:'',driveRead:0,folderStamp:0,webRevision:0,
    terms:{bind(){}},history:{clear(){}},onPresence(){},onCapacity(){},capacity(){},accountInfo:()=>'ready',
    setDirection(){},nativeDrive:()=>true,toast:m=>messages.push(m),reveal:row=>shown.push(row),
    getUIContext:()=>({postFrameCallback:({onFrame})=>queueMicrotask(onFrame)})})
  if(mode==='root')await view.loadDrive([])
  else await view.bindFavorites()
  await homeTick()
  assert.equal(view.web,true)
  assert.equal(entry.valid(),false)
  view.watchLogin()
  assert.ok(accept)
  if(mode==='switch'){
    const other=(await store.list('quark')).find(row=>row.id!==owner)
    await store.select('quark',other.id)
    await store.select('quark',owner)
  }
  if(mode==='manual')await store.prepareLogin('quark',owner)
  if(mode==='replaced')await store.prepareLogin('quark')
  if(mode==='forgotten')await store.forget('quark',owner)
  if(mode==='different')auth.subject='second'
  if(mode==='unknown')auth.subject=''
  if(mode==='changed'){
    const book=JSON.parse(database.prepare('SELECT items FROM file_favorites').get().items)
    book.rows[0].path[0].name='changed'
    database.prepare('UPDATE file_favorites SET items=?').run(JSON.stringify(book))
  }
  await store.accept(store.begin(auth),auth,auth.subject,auth.subject)
  if(mode==='closed')view.disposed=true
  const fresh={close(){},async list(id){
    trips.push(id)
    if(id==='0')return [mode==='moved'?{...folder(),name:'changed'}:folder()]
    if(mode==='changedDuringRead')await FileFavorites.bind('quark').remove(saved.id)
    if(mode==='again')throw Error('expired')
    return [{...file(),grant:'fresh'}]
  }}
  accept(fresh,[])
  await homeTick()
  assert.equal(entry.valid(),false)
  assert.equal(index.favoriteValid(),false)
  await assert.rejects(entry.remove())
  return {trips,shown,view,messages}
}

test('a personal bookmark can reopen once after its own verified login, including expiry inside the breadcrumb',async t=>{
  for(const mode of ['root','ancestor']){
    const {view,shown,trips}=await revisit(t,mode)
    assert.deepEqual(trips,['0','0','parent'],mode)
    assert.deepEqual(view.stack.map(row=>row.id),['parent'])
    assert.deepEqual(shown.map(row=>row.grant),['fresh'])
    assert.equal(view.personalTarget,'')
    assert.equal(view.favoriteValid,undefined)
    assert.equal(view.savedFiles[0].lastOpenedAt,undefined)
  }
})

test('manual login, replacement, account switches and changed bookmarks cannot inherit an automatic visit',async t=>{
  for(const mode of ['manual','replaced','different','unknown','switch','forgotten','closed','changed','moved','changedDuringRead','again']){
    const {view,shown,trips}=await revisit(t,mode)
    assert.deepEqual(shown,[],mode)
    if(!['changedDuringRead','again'].includes(mode))assert.ok(!trips.includes('parent'),mode)
    if(mode!=='closed')assert.equal(view.personalTarget,'',mode)
  }
})

test('a favorite expiry proof is issued only to the active verified owner and is consumed once',async t=>{
  const {database,login,webLogin,store}=await setup()
  t.after(()=>database.close())
  await webLogin('','first')
  const unknown=store.ownerId('quark')
  assert.equal(await store.expireForFavorite('quark',unknown),undefined)
  assert.ok(store.expired('quark'))
  await login('first')
  const owner=store.ownerId('quark')
  const auth=store.active('quark')
  assert.equal(await store.expireForFavorite('quark',unknown),undefined)
  assert.equal(store.ownerId('quark'),owner)
  const confirm=await store.expireForFavorite('quark',owner)
  assert.ok(store.expired('quark'))
  await store.prepareLogin('quark')
  await store.accept(store.begin(auth),auth,auth.subject,auth.subject)
  assert.equal(confirm(),true)
  assert.equal(confirm(),false)
})
