// The only filesystem reads load source. Simulate the provider, HTTP, cache,
// account, network binding, timers and consumer handle entirely in memory.
import { createHash } from 'node:crypto'
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { stripTypeScriptTypes } from 'node:module'
import { readFileSync } from 'node:fs'

const code = path => readFileSync(new URL('../entry/src/main/ets/' + path, import.meta.url), 'utf8')
const source = ['cloud/uploads/UploadFile.ets','transfers/TransferModel.ts','transfers/DownloadSource.ets',
  'transfers/RangePool.ets','transfers/Pan115Ticket.ets','cloud/copy/CopyRanges.ets','cloud/Files.ts','cloud/Capabilities.ts','cloud/ContentLinks.ts','media/OnlineReader.ets',
  'transfers/DriveLength.ets','cloud/copy/CopySource.ets','cloud/copy/CopyPolicy.ets',
  'cloud/copy/CopyCache.ets','cloud/copy/DriveCopy.ets'].map(code)
  .join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const build = new Function('hash','fs','statfs','util','rcp','DriveLogin','AccountStore','WifiAccess','setInterval',
  'clearInterval','Date','Queue','deviceInfo','mimeOf','extension',stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn {DriveCopy,copySelection,familyCopyPath,destinationIssue}')
const FamilySpaces = new Function(stripTypeScriptTypes(code('cloud/drives/FamilySpaces.ts')
  .replace(/^import .+$/gm,'').replace(/^export /gm,''),{mode:'transform'})+'\nreturn FamilySpaces')()

const root = '/sandbox/cache'
const chunk = 4 * 1024 * 1024
const attemptDir = i => root + '/wenxi-drive-copy-v1-' + String(i).padStart(32,'0') + '-CACHE1'
const flush = () => new Promise(done => setImmediate(done))

function fixture(data = Buffer.from('fixture-data')) {
  const handles = new Map(), entries = new Map(), requests = [], events = [], timers = new Map()
  let seq = 0, clock = 1000
  const state = {
    configured:0,limit:0,retries:2,data, owner:'ownerA', book: {}, current:true, validWifi:true, wifiAvailable:true,
    free:10 * chunk, parent:'folder-id', url:'https://cdn.quark.cn/files/original?sig=sample',
    headers:{Cookie:'__pus=fixture'}, version:'"fixture-v1"', type:'application/octet-stream',
    row:{id:'source-id',name:'record.dat',bytes:data.length,modified:1740000000000,
      folder:false,download:'https://do-not-use.example/no'},
    opens:0, closes:0, lists:0, directs:0, directory:0, peak:0, pins:0, releases:0, blocked:false
  }
  const put = (name,kind,bytes=Buffer.alloc(0)) => {
    const entry = {kind,ino:BigInt(++seq),bytes}
    entries.set(name,entry)
    return entry
  }
  const info = node => {
    if (!node) throw new Error('missing: /sandbox/private')
    return {location:1,mtime:1,ino:node.ino,size:node.bytes.length,isDirectory:()=>node.kind==='dir',
      isFile:()=>node.kind==='file',isSymbolicLink:()=>node.kind==='link'}
  }
  put(root,'dir')
  const fs = {
    OpenMode:{READ_ONLY:0,WRITE_ONLY:1,CREATE:2,NOFOLLOW:4,NONBLOCK:8},
    async lstat(path){return info(entries.get(path))},
    async stat(fd){return info(handles.get(fd)?.node)},
    async mkdtemp(prefix){
      assert.match(prefix,/^\/sandbox\/cache\/wenxi-drive-copy-v1-[0-9a-f]{32}-XXXXXX$/)
      if (state.badPath) return state.badPath
      const path=prefix.replace(/XXXXXX$/,'CACHE1')
      assert.ok(!entries.has(path))
      put(path,'dir')
      state.onDir?.(path,put)
      return path
    },
    async listFile(dir,options){
      assert.equal(entries.get(dir)?.kind,'dir')
      return [...entries.keys()].filter(p=>p.startsWith(dir+'/')).map(p=>p.slice(dir.length+1))
        .filter(name=>!name.includes('/')).slice(0,options?.listNum??Infinity)
    },
    async open(path,mode){
      assert.ok(mode & 4)
      const node=entries.get(path)??((mode&2)?put(path,'file'):null)
      if (!node||node.kind!=='file') throw new Error('cannot open')
      const file={fd:++seq,name:path.split('/').at(-1),position:0,path,mode,node}
      handles.set(file.fd,file)
      return file
    },
    async write(fd,data,{offset}){
      const handle=handles.get(fd)
      assert.ok(handle.mode&1)
      if (state.shortWrite) return data.byteLength-1
      if (state.sparse) {
        if (!handle.node.bytes.length) handle.node.bytes=Buffer.alloc(state.data.length)
        await state.beforeWrite?.(offset,fd)
        assert.ok(handles.has(fd),'all writes must finish before the cache is closed')
        assert.ok(offset>=0 && offset+data.byteLength<=handle.node.bytes.length)
        handle.node.bytes.set(new Uint8Array(data),offset)
        state.written=(state.written??0)+data.byteLength
      } else {
        assert.equal(handle.node.bytes.length,offset)
        handle.node.bytes=Buffer.concat([handle.node.bytes,Buffer.from(data)])
      }
      events.push('write')
      return data.byteLength
    },
    async read(fd,bytes,{offset,length}){
      const content=handles.get(fd).node.bytes.subarray(offset,offset+length)
      new Uint8Array(bytes).set(content)
      return content.length
    },
    async fsync(){state.onSync?.(entries,put)},
    async close(file){assert.ok(handles.delete(file.fd))},
    async unlink(path){
      assert.equal(entries.get(path)?.kind,'file')
      assert.ok(![...handles.values()].some(handle=>handle.path===path))
      assert.match(path,/\/wenxi-drive-copy-v1-[a-f0-9]{32}-[A-Za-z0-9]{6}\/original$/)
      entries.delete(path)
    },
    async rmdir(path){
      assert.equal(entries.get(path)?.kind,'dir')
      assert.deepEqual(await fs.listFile(path),[])
      entries.delete(path)
    }
  }
  const accountStore={verifyCopy:(binding,subject,source)=>source===true&&subject==='A'&&binding.ownerId==='B',
    active:()=>({subject:state.subject}),canRelogin:()=>!!state.subject,
    ownerId:()=>state.owner, watching:()=>{const book=state.book;return ()=>book===state.book}}
  const login={
    expired:err=>err.message.includes('登录已过期'),
    async open(){
      state.opens++
      if (state.loggedOut) return undefined
      return {
        async connect(){if (state.connectError) throw new Error(state.connectError)},
        async identify(){if(state.onIdentify) return state.onIdentify();return state.identity},
        async list(parent){
          if (state.familyList) return state.familyList(parent,++state.lists)
          assert.equal(parent,state.parent)
          state.lists++
          events.push('list')
          return state.list?.(state.lists)??[{...state.row}]
        },
        async transferMd5(row){
          assert.equal(row.grant,state.row.grant)
          return state.metadata
        },
        async direct(row){
          assert.notEqual(row,state.row)
          assert.equal(row.id,state.row.id)
          state.directs++
          events.push('direct')
          if (state.directError) throw new Error(state.directError)
          return {url:state.url,headers:state.headers,bytes:state.ticketBytes}
        },
        close(){state.closes++}
      }
    }
  }
  const rcp={
    Request:class {constructor(url,method,headers){Object.assign(this,{url,method,headers})}},
    createSession({requestConfiguration}){
      assert.equal(requestConfiguration.transfer.autoRedirect,false)
      return {
        async fetch(req) {
          requests.push(req)
          events.push('read')
          assert.equal(req.method,'GET')
          const [start,end]=req.headers.Range.slice(6).split('-').map(Number)
          if (state.blocked) return new Promise(()=>{})
          const bytes=data.subarray(start,end+1)
          state.peak=Math.max(state.peak,bytes.length)
          const reply={statusCode:206,headers:{
            'Content-Range':'bytes '+start+'-'+end+'/'+data.length,'Content-Length':String(bytes.length),
            'Content-Type':state.type,ETag:state.version
          }}
          if (!state.version) delete reply.headers.ETag
          await state.onResponse?.(reply,req,requests.length)
          req.destination(bytes.slice(0,7).buffer.slice(bytes.byteOffset,bytes.byteOffset+Math.min(7,bytes.length)))
          if (bytes.length>7) req.destination(bytes.buffer.slice(bytes.byteOffset+7,bytes.byteOffset+bytes.length))
          return reply
        },
        cancel(){events.push('cancel')},close(){events.push('close')}
      }
    }
  }
  const wifi={
    async acquire(){state.pins++;return state.wifiAvailable},
    valid(){return state.validWifi},bound(){return state.validWifi},unmetered(){return !state.metered},
    async release(){state.releases++}
  }
  const util={TextEncoder:class {encodeInto(v){return new TextEncoder().encode(v)}},generateRandomUUID:()=>String(++state.directory).padStart(32,'0')}
  const hash={createHash(algorithm){
    const instance=createHash(algorithm)
    return {update:block=>instance.update(Buffer.from(block)),digest:()=>instance.digest('hex').toUpperCase()}
  }}
  const {DriveCopy,copySelection,familyCopyPath,destinationIssue}=build(hash,fs,{getFreeSize:async()=>state.free},util,rcp,login,accountStore,wifi,
    fn=>{timers.set(++seq,fn);return seq},id=>timers.delete(id),{now:()=>clock},
    {configuredLanes:()=>state.configured,options:()=>({limit:state.limit,retryLimit:state.retries})},
    {sdkApiVersion:26},()=>'',()=>'' )
  const context={cacheDir:root}
  const source=(wifi=true,file=state.row,platform='quark',binding)=>
    new DriveCopy(context,platform,state.parent,file,wifi,()=>state.current,binding)
  const cleanup=async(copy,file)=>{
    if (file) await fs.close(file)
    await copy.dispose()
    await copy.dispose()
    assert.equal(handles.size,0)
    assert.equal(timers.size,0)
    assert.deepEqual([...entries.keys()],[root])
  }
  const tick=ms=>{clock+=ms;for(const fn of timers.values())fn()}
  return {state,source,fs,handles,entries,requests,events,timers,cleanup,tick,DriveCopy,context,put,copySelection,familyCopyPath,destinationIssue}
}

// Exercise the real, scoped FamilySpaces locators using only the in-memory
// transfer fixture above. No household data or persistent copy records.
function familyFixture(platform='tianyi'){
  const f=fixture()
  const {state:s}=f
  const spaces=new FamilySpaces(platform)
  const root=spaces.publish(spaces.begin(),[{id:'1',name:'家庭云'}])[1]
  const dir=spaces.children([{id:'2',name:'资料',folder:true,bytes:0,download:''}],spaces.locate(root.id,true))[0]
  s.parent=dir.id
  s.row=spaces.children([{...s.row,id:'3',download:''}],spaces.locate(dir.id,true))[0]
  if(platform==='wopan') Object.assign(s.row,{contentRevision:'a'.repeat(64),grant:'local'})
  s.identity=s.subject=platform==='c139'?'':'A'
  s.onIdentify=()=>{assert.notEqual(platform,'c139');return s.identity}
  s.headers={'User-Agent':'test'}
  s.url='https://'+({tianyi:'download.cloud.189.cn',c139:'yun.139.com',wopan:'cdn.pan.wo.cn'})[platform]+'/file'
  const parents=[]
  const listing=id=>{
    parents.push(id)
    if(id==='@spaces') return [{...root}]
    if(id===root.id) return [{...dir}]
    assert.equal(id,dir.id)
    return [{...s.row}]
  }
  s.familyList=listing
  const path=[root,dir],binding={platform:'quark',ownerId:'B',valid:()=>true}
  const copy=(dirs=path,item=s.row,target=binding)=>new f.DriveCopy(f.context,platform,s.parent,item,true,
    ()=>s.current,target,undefined,dirs)
  return {...f,root,dir,path,parents,copy,listing,binding}
}

test('family copies must re-list membership and every parent before and after a full read, without rapid writes or recovery',async()=>{
  for (const platform of ['c139','tianyi','wopan']) {
    const f=familyFixture(platform)
    const {state:s,path,root,dir}=f
    assert.ok(f.familyCopyPath(platform,path))
    assert.equal(f.copySelection(s.row,platform),false)
    assert.equal(f.copySelection(s.row,platform,path),true)
    assert.equal(f.copySelection(dir,platform,[root]),true)
    assert.throws(()=>new f.DriveCopy(f.context,platform,root.id,dir,true,()=>true,f.binding,undefined,[root]),/copy-denied/)
    const copy=f.copy()
    assert.equal(copy.manualResume,true)
    assert.equal(copy.origin(),undefined)
    assert.equal(copy.pendingLength,false)
    const handle=await copy.prepare(()=>{},()=>{},async()=>assert.fail('no rapid write for a family file'))
    assert.deepEqual(f.handles.get(handle.fd).node.bytes,s.data)
    assert.deepEqual(f.parents,['@spaces',root.id,dir.id,'@spaces',root.id,dir.id])
    assert.equal(s.directs,2)
    assert.equal(f.requests.length,2)
    assert.equal(f.requests.at(-1).headers.Range,'bytes=0-0')
    assert.equal(f.requests.at(-1).headers['If-Range'],undefined)
    await f.cleanup(copy,handle)
  }
})

test('household locators do not authorize folders, unversioned or restricted rows, mixed paths or a same-provider target',()=>{
  const f=familyFixture()
  const {state:s,root,dir,path}=f
  for(const patch of [{folder:true},{readOnly:false},{id:'3'},{spaceId:'@tianyi:2'},{space:true},
    {downloadBlocked:true},{restoreBlocked:true},{exactBytes:false},{bytes:0},{modified:undefined},{name:'entry.m3u8'}]){
    assert.throws(()=>f.copy(path,{...s.row,...patch}),/copy-denied/)
  }
  for(const bad of [[],[root],[dir],[dir,root],[root,{...dir,spaceId:'@tianyi:2'}],
    [root,{...dir,readOnly:false}],[root,dir,dir],[root,{...dir,downloadBlocked:true}]]){
    assert.throws(()=>f.copy(bad),/copy-denied/)
  }
  assert.throws(()=>f.copy(path,s.row,{...f.binding,platform:'tianyi'}),/copy-denied/)
  const wo=familyFixture('wopan')
  assert.throws(()=>wo.copy(wo.path,{...wo.state.row,contentRevision:undefined}),/copy-denied/)
})

test('picker exposes names only to the target checker and binds explicit family copies to the original listing',async()=>{
  const f=familyFixture('c139'),s=f.state,queued=[]
  const model=code('cloud/copy/CopyDestination.ets').split('  build() {')[0].replace(/^import .+$/gm,'')
    .replace(/@Component\s+export struct CopyDestination/,'class CopyDestination').replaceAll('@State ','')+'}'
  const store={ownerId:()=>s.owner,watching:()=>()=>true,copyRows:()=>[{id:f.binding.ownerId,selected:true}]}
  const queue={supports:()=>true,copy:async(_,platform,destination,items)=>{
    assert.equal(platform,f.binding.platform)
    assert.equal(destination,'0')
    queued.push(...items)
    return items.length
  }}
  const Picker=new Function('AccountStore','providers','UploadQueue','Queue','DriveCopy','touchFeedback',
    'copySelection','familyCopyPath',stripTypeScriptTypes(model,{mode:'transform'})+';return CopyDestination')(
      store,[{id:'c139'},{id:f.binding.platform}],queue,{options:()=>({wifi:true})},f.DriveCopy,()=>{},f.copySelection,f.familyCopyPath)
  let original=true
  const ui=Object.assign(new Picker(),{platform:'c139',parent:s.parent,selection:[s.row],sourcePaths:[f.path],
    familyCurrent:()=>original,getUIContext:()=>({getHostContext:()=>f.context,getPromptAction:()=>({showToast(){}})})})
  ui.aboutToAppear()
  assert.deepEqual(ui.entries.map(t=>t.platform),[f.binding.platform])
  assert.equal(queued.length,0)
  const names=ui.destinationNames()
  assert.deepEqual(names,[{id:'',name:s.row.name,bytes:s.row.bytes,folder:false,download:''}])
  assert.equal(f.destinationIssue(names,'',[],[],false,true),'')
  assert.ok(f.destinationIssue(names,'',[f.root],[],false,true))
  assert.ok(f.destinationIssue(names,'',[],names,false,true))
  assert.ok(f.destinationIssue(ui.selection,'',[],[],false,true))
  assert.equal(s.row.readOnly,true)
  Object.assign(ui,{owner:{uploadSpace:()=>''},target:ui.entries[0],binding:f.binding})
  ui.sourcePaths=[]
  await ui.submit('0')
  assert.equal(queued.length,0)
  ui.sourcePaths=[f.path]
  await ui.submit('0')
  assert.equal(queued.length,1)
  assert.equal(queued[0].manualResume,true)
  assert.equal(queued[0].valid(),true)
  original=false
  ui.familyCurrent=()=>true
  assert.equal(queued[0].valid(),false)
  assert.deepEqual(ui.destinationNames(),[])
  await ui.submit('0')
  assert.equal(queued.length,1)
  assert.equal(s.opens,0)
})

test('family reads stop on changed account, missing household, revoked permission, substituted content or invalidated listing',async()=>{
  for(const mode of ['owner','profile','expired','household','moved','denied','replaced','receipt','weak','version','cancel']){
    const f=familyFixture(mode==='replaced'?'wopan':mode==='expired'||mode==='cancel'?'c139':'tianyi')
    const {state:s}=f
    const copy=f.copy()
    if(mode==='profile') s.identity='B'
    if(mode==='owner') s.owner='B'
    if(mode==='expired') s.book={}
    if(mode==='weak') s.version='W/"old"'
    s.familyList=(id,index)=>{
      const rows=f.listing(id)
      if(index===4&&mode==='household')return []
      if(index===5&&mode==='moved')rows[0].name+='2'
      if(index===6&&mode==='denied')rows[0].downloadBlocked=true
      if(index===6&&mode==='replaced')rows[0].contentRevision='b'.repeat(64)
      if(index===6&&mode==='receipt')rows[0].modified++
      return rows
    }
    s.onResponse=(reply,req,n)=>{
      if(mode==='version'&&n===2)reply.headers.ETag='"other"'
      if(mode==='cancel')s.current=false
    }
    await assert.rejects(copy.prepare(()=>{},()=>{}),/copy-changed|copy-reply|account/)
    if(['owner','profile','expired'].includes(mode))assert.equal(s.directs,0)
    assert.equal(copy.origin(),undefined)
    await f.cleanup(copy)
  }
})

test('an interrupted household recheck releases all bytes and a manual retry cannot silently switch the selected version',async()=>{
  const f=familyFixture('c139'),copy=f.copy()
  f.state.onResponse=(reply,req,n)=>{if(n===2)reply.statusCode=503}
  await assert.rejects(copy.prepare(()=>{},()=>{}),/copy-network/)
  await f.cleanup(copy)
  assert.equal(f.requests.length,2)
  f.state.version='"new-entity"'
  await assert.rejects(copy.prepare(()=>{},()=>{}),/copy-changed/)
  await f.cleanup(copy)
  assert.equal(f.requests.length,3)
  assert.equal(copy.origin(),undefined)
})

test('PikPak relays verify binary GCID pieces across range boundaries, including the last short piece', async()=>{
  const data=Buffer.alloc(chunk+262144+17)
  for(let i=0;i<data.length;i++) data[i]=(i*7)%256
  const checksum=createHash('sha1')
  for(let offset=0;offset<data.length;offset+=262144){
    checksum.update(createHash('sha1').update(data.subarray(offset,offset+262144)).digest())
  }
  const revision='gcid:'+checksum.digest('hex')
  for(const mode of ['valid','replaced','changed-last-byte','empty']) {
    const bytes=mode==='empty'?Buffer.alloc(0):Buffer.from(data)
    if(mode==='changed-last-byte') bytes[bytes.length-1]^=1
    const f=fixture(bytes)
    f.state.headers={'User-Agent':'test'}
    f.state.url='https://cdn.mypikpak.com/original'
    f.state.row.contentRevision=revision
    const copy=f.source(true,f.state.row,'pikpak')
    if(mode==='replaced')f.state.row.contentRevision='gcid:'+'a'.repeat(40)
    const read=copy.prepare(()=>{},()=>{},async()=>assert.fail('GCID cannot authorize MD5 reuse'))
    if(mode==='valid') {
      const file=await read
      assert.deepEqual(f.handles.get(file.fd).node.bytes,data)
      assert.equal(f.state.peak,chunk)
      await f.cleanup(copy,file)
    }else{
      await assert.rejects(read, mode==='empty'?/copy-reply/:/copy-changed/)
      await f.cleanup(copy)
    }
    assert.equal(f.requests.length,mode==='empty'||mode==='replaced'?0:2,mode)
  }
})

test('personal copies retain the rounded listing separately from the exact, measured file length', async () => {
  for (const platform of ['ilanzou','feijipan','lanzou','ctfile']) {
    const f = fixture()
    const {state} = f
    state.headers = {'User-Agent':'test'}
    state.url = 'https://cdn.'+platform+'.com/private?sig=sample'
    Object.assign(state.row, {exactBytes:false,bytes:1024})
    const source = f.source(true,state.row,platform)
    const accepted = []
    const file = await source.prepare(()=>{},()=>{},undefined,size=>accepted.push(size))
    assert.deepEqual(accepted,[state.data.length])
    assert.equal(state.directs,1)
    assert.equal(state.lists,2)
    assert.equal(source.bytes,state.data.length)
    assert.equal(state.row.bytes,1024)
    assert.deepEqual(f.requests.map(r=>r.headers.Range),['bytes=0-0','bytes=0-'+(state.data.length-1)])
    await f.cleanup(source,file)
  }
  const f = fixture()
  Object.assign(f.state.row,{exactBytes:false,bytes:1024})
  f.state.headers = {}
  const source = f.source(true,f.state.row,'lanzou')
  await source.measure(()=>{})
  assert.equal(source.bytes,f.state.data.length)
  assert.equal(f.state.pins,f.state.releases)
  assert.equal(f.state.directory,0)
  f.state.row.exactBytes = true
  await assert.rejects(source.prepare(()=>{},()=>{}),/copy-changed/)
  assert.equal(f.requests.length,1)
  await f.cleanup(source)
})

const prepare=(copy,check=()=>{},progress=()=>{})=>copy.prepare(check,progress)
const reject=async(task,code)=>assert.rejects(task,err=>err.message===code)

test('copy revalidates the original twice, binds Wi-Fi, streams bounded ranges, and returns a fresh read-only fd', async()=>{
  const f=fixture(Buffer.alloc(chunk+13,65))
  const copy=f.source(), progress=[]
  const file=await prepare(copy,undefined,n=>progress.push(n))
  assert.equal(copy.name,f.state.row.name)
  assert.equal(copy.bytes,f.state.row.bytes)
  assert.equal(file.mode & 3,0)
  assert.equal(file.position,0)
  assert.equal(file.name,'original')
  assert.deepEqual(progress,[0,chunk,chunk+13])
  assert.equal(f.state.lists,2)
  assert.deepEqual(f.events,['list','direct','read','write','read','write','close','list'])
  assert.equal(f.state.peak,chunk)
  assert.equal(f.state.releases,0)
  copy.checkNetwork()
  f.state.validWifi=false
  assert.throws(()=>copy.checkNetwork(),/copy-wifi/)
  f.state.validWifi=true
  assert.equal(f.state.pins,1)
  assert.equal(f.state.closes,1)
  assert.equal(f.requests[0].headers['Accept-Encoding'],'identity')
  assert.equal(f.requests[0].headers.Cookie,'__pus=fixture')
  assert.equal(f.requests[1].headers['If-Range'],f.state.version)
  assert.equal(f.requests[1].headers.Range,'bytes='+chunk+'-'+(chunk+12))
  assert.ok(file.node.bytes.equals(f.state.data))
  assert.ok(file.path.startsWith(attemptDir(1)+'/'))
  await f.DriveCopy.cleanup(f.context)
  assert.ok(f.entries.has(file.path))
  await f.cleanup(copy,file)
  assert.equal(f.state.releases,1)
  f.state.url='https://cdn.quark.cn/new?sig=renewed'
  const retry=await prepare(copy)
  assert.equal(f.requests[2].url,f.state.url)
  assert.equal(f.state.directs,2)
  assert.notEqual(retry.path,file.path)
  await f.cleanup(copy,retry)
})

test('ambiguous or unsupported sources are refused before acquiring any URL',async()=>{
  for(const change of [{id:''},{name:'../outside'},{folder:true},{space:true},{readOnly:true},
    {bytes:0},{bytes:1.1},{exactBytes:false},{name:'video.m3u8'},{name:'manifest.MPD'}]) {
    const f=fixture(),copy=f.source(true,{...f.state.row,...change})
    await reject(prepare(copy),'copy-reply')
    assert.equal(f.state.opens,0)
    await f.cleanup(copy)
  }
  for(const change of [{id:'other'},{name:'moved'},{bytes:15},{modified:1740000000100},
    {modified:undefined},{folder:true},{exactBytes:false},{spaceId:'other'},'removed','duplicate']) {
    for(const phase of [1,2]){
      const f=fixture(),copy=f.source()
      f.state.list=n=>{
        if(n!==phase) return [{...f.state.row}]
        if(change==='removed') return []
        if(change==='duplicate') return [f.state.row,{...f.state.row}]
        return [{...f.state.row,...change}]
      }
      await reject(prepare(copy),'copy-changed')
      assert.equal(f.state.directs,phase-1)
      assert.equal(f.state.releases,1)
      await f.cleanup(copy)
    }
  }
  const f=fixture()
  f.state.row.grant='900719925474099399'
  const copy=f.source(false,f.state.row,'baidu')
  f.state.row.grant='900719925474099398'
  await reject(prepare(copy),'copy-changed')
  assert.equal(f.state.directs,0)
  await f.cleanup(copy)
})

test('credentials are never sent to another origin; invalid HTTPS and redirected responses fail closed',async()=>{
  for(const url of ['http://cdn.quark.cn/a','https://cdn.quark.cn.evil.org/file','https://cdn.quark.cn@evil.org/a',
    'https://cdn.quark.cn/f?cookie=value','https://cdn.quark.cn/f?a=%0d%0a',
    'https://cdn.quark.cn:9000/f','https://cdn.quark.cn/f.m3u8','https://127.0.0.1/f']) {
    const f=fixture(),copy=f.source()
    f.state.url=url
    await reject(prepare(copy),'copy-reply')
    assert.equal(f.requests.length,0)
    await f.cleanup(copy)
  }
  const f=fixture(),copy=f.source(false)
  f.state.onResponse=r=>{r.statusCode=302;r.headers.Location='https://other.example.org/bytes'}
  await reject(prepare(copy),'copy-reply')
  assert.equal(f.requests.length,1)
  assert.equal(f.state.pins,0)
  assert.equal(f.state.releases,0)
  await f.cleanup(copy)
})

test('login/error pages and media manifests of the same length cannot masquerade as originals',async()=>{
  for(const body of ['\ufeff  <!DOCTYPE html><html>', '<!-- one --><html>', '<script>alert(1)</script>',
    '{"error":"not signed in"}','{"errno":-7}','<Error>denied</Error>',
    '#EXTM3U\n#EXT-X-VERSION:3', '<?xml version="1.0"?><MPD>']) {
    const f=fixture(Buffer.from(body)),copy=f.source()
    await reject(prepare(copy),'copy-reply')
    assert.ok(!f.events.includes('write'))
    await f.cleanup(copy)
  }
  for(const type of ['application/vnd.apple.mpegurl','application/dash+xml','application/json','text/html; charset=UTF-8']){
    const f=fixture(),copy=f.source()
    f.state.type=type
    await reject(prepare(copy),'copy-reply')
    await f.cleanup(copy)
  }
  const f=fixture(Buffer.from('{"records":[1,2,3]}'))
  f.state.row.name='records.json'
  f.state.type='application/json'
  const copy=f.source()
  const file=await prepare(copy)
  assert.ok(file.node.bytes.equals(f.state.data))
  await f.cleanup(copy,file)
})

test('cancel and dispose are idempotent even with a stalled transport; retries reacquire and reverify',async()=>{
  for(const mode of ['cancel','dispose','disconnect','timeout','replacement','guard']) {
    const f=fixture(),copy=f.source()
    f.state.blocked=true
    const signal=new Error('destination-check')
    let stale=false
    const work=prepare(copy,()=>{if(stale) throw signal})
    await flush()
    assert.equal(f.requests.length,1)
    await reject(prepare(copy),'stopped')
    const expected={cancel:'stopped',dispose:'stopped',disconnect:'copy-wifi',
      timeout:'copy-network',replacement:'account',guard:'destination-check'}[mode]
    const outcome=assert.rejects(work,err=>err.message===expected&&(mode!=='guard'||err===signal))
    if(mode==='cancel'){ copy.cancel();copy.cancel() }
    if(mode==='dispose') await Promise.all([copy.dispose(),copy.dispose()])
    if(mode==='disconnect') f.state.validWifi=false
    if(mode==='replacement') f.state.book={}
    if(mode==='guard') stale=true
    f.tick(mode==='timeout'?91000:500)
    await outcome
    assert.equal(f.state.closes,1)
    assert.ok(f.events.includes('cancel'))
    assert.equal(f.state.releases,1)
    await f.cleanup(copy)
    if(mode==='replacement'){
      assert.equal(copy.valid(),false)
      await reject(prepare(copy),'account')
      assert.equal(f.state.directs,1)
    } else {
      f.state.validWifi=true
      f.state.blocked=false
      const file=await prepare(copy)
      assert.equal(f.state.directs,2)
      await f.cleanup(copy,file)
    }
  }
})

test('a rate limit stops a copy batch while transient failures remain retryable',async()=>{
  for(const [message,reason] of [['123 请求过于频繁，请稍后重试','rate-limit'],['请求过于频繁，请稍后再试','rate-limit'],
    ['HTTP 429','rate-limit'],['请稍后重试','copy-network']]){
    const f=fixture(),copy=f.source()
    f.state.directError=message
    await reject(prepare(copy),reason)
    assert.equal(f.requests.length,0)
    await f.cleanup(copy)
  }
  for(const [status,reason] of [[429,'rate-limit'],[503,'copy-network'],[403,'copy-reply']]) {
    const f=fixture(),copy=f.source()
    f.state.onResponse=reply=>{reply.statusCode=status}
    await reject(prepare(copy),reason)
    assert.equal(f.requests.length,1)
    assert.ok(!f.events.includes('write'))
    await f.cleanup(copy)
  }
})

test('the source must retain its account through read completion and provider errors never expose secrets',async()=>{
  for(const mode of ['owner','ownerless','loggedOut','expired','account','unreadable','link','denied']) {
    const f=fixture()
    if(mode==='ownerless') f.state.owner=''
    const copy=f.source()
    if(mode==='owner') f.state.owner='other'
    if(mode==='loggedOut') f.state.loggedOut=true
    if(mode==='expired') f.state.connectError='登录已过期 https://cdn.example/?secret=fixture'
    if(mode==='account') f.state.onResponse=()=>{f.state.current=false}
    if(mode==='unreadable') f.state.directError='network https://cdn.example/?secret=fixture'
    if(mode==='link') f.state.directError='未提供可用直链 https://cdn.example/?secret=fixture'
    if(mode==='denied') f.state.onResponse=r=>{r.statusCode=403}
    await reject(prepare(copy),mode==='unreadable'?'copy-network':['link','denied'].includes(mode)?'copy-reply':'account')
    assert.ok(!f.events.includes('write'))
    if(['owner','ownerless'].includes(mode)) assert.equal(f.state.opens,0)
    await f.cleanup(copy)
  }
})

test('space reservation, Wi-Fi requirement, short writes and replaced cache files prevent upload',async()=>{
  for(const mode of ['space','wifi','short','swapped']) {
    const f=fixture(),copy=f.source()
    if(mode==='space') f.state.free=32*1024*1024+f.state.row.bytes-1
    if(mode==='wifi') f.state.wifiAvailable=false
    if(mode==='short') f.state.shortWrite=true
    if(mode==='swapped') f.state.onSync=(_entries,put)=>put(attemptDir(1)+'/original','file',f.state.data)
    await reject(prepare(copy),mode==='wifi'?'copy-wifi':'copy-space')
    if(['space','wifi'].includes(mode)) assert.equal(f.state.opens,0)
    if(mode==='swapped') {
      assert.ok(f.entries.has(attemptDir(1)+'/original'))
      assert.equal(f.handles.size,0)
    } else await f.cleanup(copy)
  }
  const f=fixture(),first=f.source(),second=f.source()
  f.state.blocked=true
  const holding=reject(prepare(first),'stopped')
  await flush()
  await reject(prepare(second),'copy-space')
  first.cancel()
  await holding
  f.state.blocked=false
  const file=await prepare(second)
  await f.cleanup(second,file)
})

test('startup reclaims only dedicated orphan payloads, never unknown names, links or nested content',async()=>{
  const f=fixture()
  for (const i of [1,2,3,4,5]) f.put(attemptDir(i),'dir')
  f.put(attemptDir(1)+'/original','file')
  f.put(attemptDir(3)+'/original','link')
  f.put(attemptDir(4)+'/original','file')
  f.put(attemptDir(4)+'/foreign','file')
  f.put(attemptDir(5)+'/original','dir')
  f.put(attemptDir(6),'link')
  f.put(root+'/wenxi-drive-copy-v1-user-data','dir')
  f.put(root+'/other','file')
  const before=[...f.entries.keys()]
  await Promise.all([f.DriveCopy.cleanup(f.context),f.DriveCopy.cleanup(f.context)])
  assert.deepEqual([...f.entries.keys()],before.filter(path=>![attemptDir(1),attemptDir(1)+'/original',attemptDir(2)].includes(path)))
  f.put(attemptDir(7),'dir')
  f.put(attemptDir(7)+'/original','file')
  await f.DriveCopy.cleanup(f.context)
  assert.ok(f.entries.has(attemptDir(7)+'/original'))
  const unsafe=fixture(),copy=unsafe.source()
  unsafe.state.badPath=root+'/../foreign'
  await reject(prepare(copy),'copy-space')
  await unsafe.cleanup(copy)
  const linked=fixture(),other=linked.source()
  linked.put(root,'link')
  await reject(prepare(other),'copy-space')
  assert.equal(linked.state.directory,0)
})

test('original size, identity coding, exact ranges and validator continuity are mandatory',async()=>{
  for(const mode of ['total','length','encoded','start','end','missing','changed','ignored']){
    const multi=['missing','changed','ignored'].includes(mode)
    const f=fixture(multi?Buffer.alloc(chunk+5,34):Buffer.from('abcde')),copy=f.source()
    f.state.onResponse=(r,_req,n)=>{
      if(mode==='total') r.headers['Content-Range']='bytes 0-4/6'
      if(mode==='length') r.headers['Content-Length']='6'
      if(mode==='encoded') r.headers['Content-Encoding']='gzip'
      if(mode==='start') r.headers['Content-Range']='bytes 1-5/6'
      if(mode==='end') r.headers['Content-Range']='bytes 0-3/5'
      if(mode==='missing') delete r.headers.ETag
      if(mode==='changed'&&n===2) r.headers.ETag='"other"'
      if(mode==='ignored'&&n===2) r.statusCode=200
    }
    await reject(prepare(copy),['missing','ignored'].includes(mode)?'copy-reply':'copy-changed')
    if(mode==='missing') assert.equal(f.requests.length,1)
    await f.cleanup(copy)
  }
  const f=fixture(),copy=f.source()
  f.state.version=''
  f.state.onResponse=reply=>{reply.statusCode=200;delete reply.headers['Content-Range']}
  const file=await prepare(copy)
  await f.cleanup(copy,file)
})

test('Wopan source is bound to one reader revision for the entire download',async()=>{
  for(const changed of ['before','during','instance','none']){
    const f=fixture()
    f.state.url='https://storage.pan.wo.cn/example'
    f.state.headers={}
    f.state.row.grant='from-ui'
    f.state.row.contentRevision='selected'
    f.state.list=n=>[{...f.state.row,grant:n===2&&changed==='instance'?'different':'in-reader',
      contentRevision:changed==='before'||n===2&&changed==='during'?'new':'selected'}]
    const copy=f.source(false,f.state.row,'wopan')
    if(changed!=='none') {
      await reject(prepare(copy),'copy-changed')
      await f.cleanup(copy)
    } else {
      const file=await prepare(copy)
      await f.cleanup(copy,file)
    }
    assert.equal(f.state.lists,changed==='before'?1:2)
    assert.equal(f.state.directs,changed==='before'?0:1)
  }
})

const original=createHash('md5').update('fixture-data').digest('hex')
test('known personal original uses only fresh metadata on a confirmed hit, even without cache space',async()=>{
  for(const platform of ['uc','aliyun','pan123','guangya','xunlei','tianyi','baidu']) {
    const f=fixture()
    if(platform==='baidu'){f.state.row.grant='9007199254740993';f.state.metadata=original}
    else f.state.row.md5=original.toUpperCase()
    f.state.free=0
    const copy=f.source(true,f.state.row,platform)
    const got=[]
    const handle=await copy.prepare(()=>{},()=>assert.fail('no relay'),async md5=>{got.push(md5);return true})
    assert.deepEqual(got,[original])
    assert.equal(handle,undefined)
    assert.equal(f.state.directs,0)
    assert.equal(f.requests.length,0)
    assert.equal(f.state.lists,1)
    assert.equal(f.state.directory,0)
    assert.equal(f.state.releases,0)
    await f.cleanup(copy)
    assert.equal(f.state.releases,1)
  }
})

test('only an explicit miss falls back, and only after checking the source again',async()=>{
  for(const outcome of ['miss','changed','uncertain','switch','wifi','stale','blocked']){
    const f=fixture()
    f.state.url='https://cdn.uc.cn/files/file'
    f.state.row.md5=original
    const copy=f.source(true,f.state.row,'uc')
    if(outcome==='stale') f.state.row.md5='b'.repeat(32)
    if(outcome==='blocked') f.state.row.downloadBlocked=true
    let probes=0
    const task=copy.prepare(()=>{},()=>{},async md5=>{
      probes++
      assert.equal(md5,original)
      assert.equal(f.state.directory,0)
      if(outcome==='uncertain')throw new Error('unexpected remote response')
      if(outcome==='changed')f.state.row.md5='a'.repeat(32)
      if(outcome==='switch')f.state.owner='different'
      if(outcome==='wifi')f.state.validWifi=false
      return false
    })
    if(outcome==='miss'){
      const file=await task
      assert.equal(f.state.lists,3)
      assert.equal(f.state.directs,1)
      assert.equal(f.requests.length,1)
      await f.cleanup(copy,file)
    }else{
      await reject(task,{changed:'copy-changed',uncertain:'copy-network',stale:'copy-changed',
        blocked:'copy-changed',switch:'account',wifi:'copy-wifi'}[outcome])
      assert.equal(f.state.directs,0)
      await f.cleanup(copy)
    }
    assert.equal(probes,['blocked','stale'].includes(outcome)?0:1)
    assert.equal(f.state.releases,1)
  }
})

test('a Quark identifier or partial digest cannot be offered as the whole file',async()=>{
  for(const [platform,md5] of [['quark',original],['uc',original.slice(0,30)],['uc',[original]]]){
    const f=fixture()
    f.state.row.md5=md5
    if(platform==='uc')f.state.url='https://cdn.uc.cn/files/file'
    const copy=f.source(false,f.state.row,platform)
    const file=await copy.prepare(()=>{},()=>{},()=>assert.fail('untrusted hash'))
    assert.equal(f.state.directs,1)
    await f.cleanup(copy,file)
  }
})

test('a same-length response for different bytes cannot be passed to the destination after a miss',async()=>{
  for(const platform of ['uc','baidu']){
    const f=fixture(Buffer.from('other bytes'))
    const md5=createHash('md5').update('real object').digest('hex')
    if(platform==='uc')f.state.row.md5=md5
    else{f.state.metadata=md5;f.state.row.grant='353'}
    f.state.url=platform==='uc'?'https://cdn.uc.cn/files/file':'https://d.pcs.baidu.com/file/record'
    const copy=f.source(true,f.state.row,platform)
    await reject(copy.prepare(()=>{},()=>{},async ()=>false),'copy-changed')
    assert.equal(f.requests.length,1)
    await f.cleanup(copy)
  }
})

test('multi-block relay verifies the original before handing a read handle to a non-rapid destination',async()=>{
  const f=fixture(Buffer.alloc(chunk+8311,46))
  f.state.row.md5=createHash('md5').update(f.state.data).digest('hex')
  f.state.url='https://cdn.uc.cn/files/file'
  const copy=f.source(true,f.state.row,'uc')
  const file=await prepare(copy)
  assert.equal(f.requests.length,2)
  await f.cleanup(copy,file)
})

test('same-platform relay verifies the active provider identity before and after reading the original',async()=>{
  for(const mode of ['first','changed','ok']){
    const f=fixture(Buffer.from('verified'))
    f.state.identity=mode==='first'?'B':'A'
    if(mode==='changed')f.state.onResponse=()=>{f.state.identity='B'}
    const source=f.source(true,f.state.row,'quark',{ownerId:'B',platform:'quark',valid:()=>true})
    if(mode==='ok'){
      const handle=await prepare(source)
      await f.cleanup(source,handle)
    }else{
      await reject(prepare(source),'account')
      assert.equal(f.state.directs,mode==='first'?0:1)
      await f.cleanup(source)
    }
  }
})

function relayFixture(){
  // Only virtual descriptors are used. Distinct offsets come from the
  // real ArkTS source, so interchanged or duplicated slices cannot pass.
  const data=Buffer.alloc(4*chunk+251,Buffer.from(code('cloud/copy/DriveCopy.ets')))
  const f=fixture(data)
  Object.assign(f.state,{sparse:true,free:128*1024*1024,configured:8,headers:{},
    url:'https://drive.uc.cn/files/original',working:0,concurrent:0})
  f.state.row.md5=createHash('md5').update(data).digest('hex')
  f.state.onResponse=async(r,req,n)=>{
    f.state.concurrent=Math.max(f.state.concurrent,++f.state.working)
    await flush()
    if(n%3===1)await flush()
    f.state.working--
  }
  return f
}

test('drive relay uses shared native range lanes, exact offsets, verified MD5 and a single disk reservation',async()=>{
  const f=relayFixture(),s=f.state,copy=f.source(true,s.row,'uc')
  const sizes=[]
  const file=await prepare(copy,undefined,n=>sizes.push(n))
  assert.equal(s.concurrent,8)
  assert.equal(s.written,s.row.bytes)
  assert.equal(s.working,0)
  assert.equal(s.pins-s.releases,1)
  assert.equal(copy.verifiedDigest,s.row.md5)
  assert.deepEqual(file.node.bytes,s.data)
  assert.equal(f.requests[0].headers.Range,'bytes=0-8191')
  assert.ok(f.requests.slice(1).every(req=>req.headers['If-Range']===s.version))
  assert.equal(new Set(f.requests.map(req=>req.headers.Range)).size,f.requests.length)
  assert.equal(sizes.at(-1),s.data.length)
  assert.ok(sizes.every((v,i)=>!i||v>sizes[i-1]))
  await f.cleanup(copy,file)
  assert.equal(s.pins,s.releases)
})

test('a serial relay obeys the chosen one-lane setting and reauthorizes a CDN rejection without mixed bytes',async()=>{
  for(const mode of ['renewed','changed','prefix','disabled','switched','same']){
    const f=fixture(Buffer.alloc(chunk+15,Buffer.from(code('cloud/copy/DriveCopy.ets'))))
    const s=f.state, copy=f.source()
    s.sparse=true
    s.configured=1
    s.retries=mode==='disabled'?0:2
    s.onResponse=(r,req,n)=>{
      if(n===2){
        r.statusCode=410
        if(mode!=='same')s.url+='&rev=2'
        if(mode==='switched')s.current=false
        if(mode==='changed')s.version='"second"'
        if(mode==='prefix')s.data[0]^=1
      }
    }
    if(mode==='renewed'){
      const file=await prepare(copy)
      assert.equal(f.requests.length,4)
      assert.equal(f.requests[0].headers.Range,f.requests[2].headers.Range)
      assert.equal(f.requests[2].url,s.url)
      assert.deepEqual(file.node.bytes,s.data)
      assert.equal(s.directory,1)
      await f.cleanup(copy,file)
    }else{
      await reject(prepare(copy),mode==='switched'?'account':['changed','prefix'].includes(mode)?'copy-changed':'copy-reply')
      assert.equal(s.directs,['disabled','switched'].includes(mode)?1:2,mode)
      assert.equal(s.written,chunk,mode)
      await f.cleanup(copy)
    }
  }
})

test('stopping a parallel relay drains outstanding disk writes before returning its cache descriptor',async()=>{
  const f=relayFixture(),s=f.state,copy=f.source(true,s.row,'uc')
  let begin,finish
  const start=new Promise(resolve=>{begin=resolve}),gate=new Promise(resolve=>{finish=resolve})
  s.beforeWrite=async(offset,fd)=>{if(offset===8192){begin(fd);await gate}}
  const pending=prepare(copy)
  const fd=await start
  copy.cancel()
  await flush()
  const held=f.handles.has(fd)
  finish()
  await reject(pending,'stopped')
  assert.ok(held)
  assert.equal(s.working,0)
  assert.equal(copy.verifiedDigest,'')
  assert.equal(s.directs,1)
  await f.cleanup(copy)
  assert.equal(s.pins,s.releases)
})

test('a 115 relay obeys the link concurrency ceiling and rejects malformed or limited data without renewal',async()=>{
  for(const mode of ['ok','etag','length','limit']){
    const f=relayFixture(),s=f.state
    s.url='https://cdn.115.com/file/original?c=2'
    const copy=f.source(false,s.row,'pan115')
    const wait=s.onResponse
    s.onResponse=async(r,req,n)=>{
      await wait(r,req,n)
      if(n!==3)return
      if(mode==='etag')r.headers.ETag='"other"'
      if(mode==='length')r.headers['Content-Length']='1'
      if(mode==='limit')r.statusCode=429
    }
    let file
    if(mode==='ok'){
      file=await prepare(copy)
      assert.deepEqual(file.node.bytes,s.data)
    }else await reject(prepare(copy),mode==='limit'?'rate-limit':'copy-changed')
    assert.equal(s.concurrent,2,mode)
    assert.equal(s.directs,1)
    await f.cleanup(copy,file)
  }
})

test('a fresh CDN grant after parallel refusal verifies the original and never revives stale writes',async()=>{
  const f=relayFixture(),s=f.state,copy=f.source(true,s.row,'uc')
  const wait=s.onResponse
  s.onResponse=async(r,req,n)=>{
    await wait(r,req,n)
    if(n===4){r.statusCode=403;s.url+='?v=2'}
  }
  const file=await prepare(copy)
  assert.equal(s.directs,2)
  assert.equal(s.directory,1)
  assert.equal(f.requests.filter(req=>req.headers.Range==='bytes=0-8191').length,2)
  assert.deepEqual(file.node.bytes,s.data)
  assert.equal(s.working,0)
  await f.cleanup(copy,file)
  assert.equal(s.pins,s.releases)
})

test('serial relays share Retry-After across tickets and resume only once the host is ready',async()=>{
  for(const status of [429,503]){
    const f=fixture(),s=f.state
    s.onResponse=(r,req,n)=>{if(n===1){r.statusCode=status;r.headers['Retry-After']='60'}}
    const first=f.source()
    await reject(prepare(first),'rate-limit')
    await f.cleanup(first)
    s.url+='&revision=2'
    const second=f.source()
    await reject(prepare(second),'rate-limit')
    await f.cleanup(second)
    assert.equal(f.requests.length,1)
    f.tick(60001)
    const third=f.source(),file=await prepare(third)
    assert.equal(f.requests.length,2)
    await f.cleanup(third,file)
  }
})

test('weak ETag plus Last-Modified switches to validated serial reads before touching the cache',async()=>{
  const f=relayFixture(),s=f.state,copy=f.source(true,s.row,'uc')
  s.version='W/"fixture-v1"'
  const modified='Wed, 30 Dec 2026 02:00:00 GMT'
  s.onResponse=(r,req,n)=>{
    r.headers['Last-Modified']=modified
    if(n===2)assert.equal(s.written,undefined)
  }
  const file=await prepare(copy)
  assert.equal(f.requests[0].headers.Range,'bytes=0-8191')
  assert.equal(f.requests[1].headers.Range,'bytes=0-'+(chunk-1))
  assert.ok(f.requests.slice(2).every(req=>req.headers['If-Range']===modified))
  assert.equal(s.written,s.row.bytes)
  assert.deepEqual(file.node.bytes,s.data)
  await f.cleanup(copy,file)
})

test('a delayed 429 takes precedence over a concurrent 403 and prevents renewal',async()=>{
  const f=relayFixture(),s=f.state,copy=f.source(true,s.row,'uc')
  let event
  s.onResponse=async(r,req,n)=>{
    if(n===2){
      event=req.configuration.tracing.httpEventsHandler
      await flush()
      await flush()
      r.statusCode=429
    }else if(n===3){
      event.onStatusCodeReceive(429)
      r.statusCode=403
      s.url+='?v=2'
    }else if(n>3)await flush()
  }
  await reject(prepare(copy),'rate-limit')
  assert.equal(s.directs,1)
  await f.cleanup(copy)
})

test('the serial reader recognizes oversized error responses even when the request is cancelled locally',async()=>{
  for(const [status,reason] of [[429,'rate-limit'],[503,'rate-limit'],[403,'copy-reply']]){
    const f=fixture(),copy=f.source()
    f.state.onResponse=(r,req)=>{
      const events=req.configuration.tracing.httpEventsHandler
      events.onStatusCodeReceive(status)
      events.onHeaderReceive({'Retry-After':'30'})
      req.destination(new ArrayBuffer(500))
      throw new Error('body exceeds cap')
    }
    await reject(prepare(copy),reason)
    assert.equal(f.requests.length,1)
    assert.equal(f.state.directs,status===403?2:1)
    assert.ok(!f.events.includes('write'))
    await f.cleanup(copy)
  }
})
