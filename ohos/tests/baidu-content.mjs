import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const source = ['Files.ts','ContentLinks.ts','BaiduContent.ets','CookieDrive.ets']
  .map(name => readFileSync(new URL('../entry/src/main/ets/cloud/' + name, import.meta.url), 'utf8'))
  .join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load = new Function('accountCookie','AccountStore','rcp','hash','util','WifiAccess','deviceInfo',
  stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn CookieDrive')
const id = '90071992547409937'
const video = {fs_id:id,path:'/演示 + #1.mp4',server_filename:'演示 + #1.mp4',size:4096,isdir:0}
const photo = {...video,path:'/照片.jpg',server_filename:'照片.jpg'}
const cdn = 'https://appall01.baidupcs.com/file/video?ticket=fixture'
const dispatcher = 'https://d.pcs.baidu.com/file/video?sign=fixture&key=1&key=2'
const cookie = 'BDUSS=fixture; STOKEN=fake'
const tick = () => new Promise(resolve=>setImmediate(resolve))
const meta = (item, dlink) => ({errno:0, info:[{...item,dlink}]})
const sample = (total=4096) => ({
  http:206, headers:{'Content-Type':'video/mp4','Content-Length':'1024','Content-Range':'bytes 0-1023/'+total},
  chunks:[Buffer.from([0,0,0,24]), Buffer.concat([Buffer.from('ftypisom'), Buffer.alloc(1012)])]
})
const jpeg = () => ({...sample(),headers:{...sample().headers,'Content-Type':'image/jpeg'},
  chunks:[Buffer.concat([Buffer.from([255,216,255]),Buffer.alloc(1021)])]})

function fixture(replies, sdkApiVersion=26) {
  const state = {version:0,calls:[],closed:0,cancelled:0,opened:0}
  const hash = {createHash(name) {
    const hash = createHash(name)
    return { update:data=>hash.update(Buffer.from(data)), digest:()=>hash.digest('hex') }
  }}
  const util = {generateRandomUUID:()=> 'e99a367c-f3ff-4e82-8f80-7def97c3d020',
    TextEncoder:class { encodeInto(s) { return new TextEncoder().encode(s) } }}
  const CookieDrive = load(async()=>cookie, {watching() {
    const expected=state.version
    return ()=>expected===state.version
  }}, {
    Request:class { constructor(url,method,headers) { Object.assign(this,{url:new URL(url),method,headers}) } },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      state.opened++
      const events=config.requestConfiguration.tracing?.httpEventsHandler
      let cancelled
      return {
        close(){ state.closed++ }, cancel(request){ state.cancelled++; cancelled=request },
        async fetch(req) {
          assert.equal(req.url.protocol,'https:')
          state.calls.push(req)
          const next=replies.shift()
          const reply=typeof next==='function'?await next(state):next
          assert.ok(reply,'unexpected request')
          if(!reply.noStatus)events?.onStatusCodeReceive?.(reply.statusEvent??reply.http??200)
          if(!reply.noHeaders)events?.onHeaderReceive?.(reply.headerEvent??reply.headers??{})
          if(reply.extraStatus)events?.onStatusCodeReceive?.(reply.extraStatus)
          if(reply.extraHeaders)events?.onHeaderReceive?.(reply.extraHeaders)
          for (const chunk of reply.chunks ?? []) {
            req.destination?.(Uint8Array.from(chunk).buffer)
            if(cancelled===req) {
              reply.afterCancel?.(state)
              if(!reply.resolved)throw Object.assign(Error('interrupted'),{code:reply.failure??1007900992})
              break
            }
          }
          return {statusCode:reply.http??200,headers:reply.headers??{},toString:()=>JSON.stringify(reply)}
        }
      }
    }
  },hash,util,{unmetered:()=>!!state.wifi},{sdkApiVersion})
  state.drive=new CookieDrive('baidu',cookie)
  state.resolve=async(playback=false)=>{
    const [file]=await state.drive.list('0')
    return state.drive.direct(Object.freeze(file),'',playback)
  }
  return state
}
const listing = item => ({errno:0,list:[item]})

test('boolean file and directory entries keep their stable Baidu IDs on both native and web listings', async()=>{
  for(const web of [true,false]) {
    const state=fixture([...(web?[{errno:-6}]:[]),{errno:0,list:[{...photo,isdir:false},
      {fs_id:'321',path:'/目录',server_filename:'目录',isdir:true}]},meta(photo,cdn),jpeg()])
    const [file,folder]=await state.drive.list('0')
    assert.deepEqual([file.folder,file.grant,folder.folder,folder.grant],[false,id,true,'321'])
    assert.equal((await state.drive.direct(file)).url,cdn)
  }
  for (const denied of [listing({...photo,can_download:0}),{...listing(photo),disableDownload:true}]) {
    const state=fixture([denied,meta(photo,cdn),{http:200}])
    await assert.rejects(state.resolve())
    assert.equal(state.calls.length,1)
  }
})

test('a cleartext metadata dispatcher is never contacted, a matching official HTTPS location is preferred', async()=>{
  const state=fixture([listing(photo),meta(photo,'http://d.pcs.baidu.com/file/download'),
    {urls:[{url:'http://d.pcs.baidu.com/object'},{url:cdn,encrypt:0}]},jpeg()])
  const result=await state.resolve()
  const locate=state.calls[2]
  assert.equal(result.url,cdn)
  assert.equal(locate.url.origin,'https://d.pcs.baidu.com')
  assert.equal(locate.url.searchParams.get('method'),'locatedownload')
  assert.equal(locate.url.searchParams.get('path'),photo.path)
  assert.equal(locate.url.searchParams.get('queryfree'),'2')
  assert.equal(locate.url.searchParams.get('channel'),'')
  assert.equal(locate.method,'GET')
  assert.equal(result.headers.Cookie,cookie)
})

test('Baidu personal video keeps the verified original length and gives neither media node account credentials',async()=>{
  const state=fixture([listing(video),meta(video,cdn),{errno:133,info:{dlink:dispatcher}},
    {http:302,headers:{Location:[cdn]}},sample()])
  const result=await state.resolve(true)
  const api=state.calls[2]
  assert.equal(api.url.href.split('?')[0],'https://pan.baidu.com/api/mediainfo')
  assert.equal(api.url.searchParams.get('path'),video.path)
  assert.equal(api.url.searchParams.get('origin'),'dlna')
  assert.equal(api.headers.Cookie,cookie)
  assert.equal(result.bytes,video.size)
  assert.equal(result.url,cdn)
  for (const probe of state.calls.slice(3)) {
    assert.equal(probe.method,'GET')
    assert.equal(probe.headers.Range,'bytes=0-1023')
    assert.equal(probe.headers.Cookie,undefined)
    assert.equal(probe.headers['Accept-Encoding'],'identity')
  }
  assert.ok(result.headers['User-Agent'])
  assert.equal(result.headers.Range,undefined)
  assert.equal(result.headers.Cookie,undefined)
  assert.deepEqual(state.drive.downloadHeaders(cdn),result.headers)
  assert.deepEqual(state.drive.downloadHeaders(dispatcher),{})
  state.version++
  assert.deepEqual(state.drive.downloadHeaders(cdn),{})
})

test('downloading a personal video obtains a fresh DLNA ticket even when the same file was just played',async()=>{
  const fresh=cdn.replace('fixture','confirmed')
  const state=fixture([listing(video),meta(video),{errno:0,dlink:cdn},sample(),
    meta(video),{errno:0,info:{fs_id:id,path:video.path,dlink:fresh}},sample()])
  const [file]=await state.drive.list('0')
  assert.equal((await state.drive.direct(file,'',true)).url,cdn)
  state.wifi=true
  const result=await state.drive.direct(file)
  assert.equal(result.url,fresh)
  assert.equal(result.bytes,video.size)
  assert.equal(result.headers.Cookie,undefined)
  for(const [i,api] of [state.calls[2],state.calls[5]].entries()) {
    assert.equal(api.url.pathname,'/api/mediainfo')
    assert.equal(api.url.searchParams.get('type'),'M3U8_FLV_264_480')
    assert.equal(api.url.searchParams.get('clienttype'),'80')
    assert.equal(api.url.searchParams.get('network_type'),i===1?'wifi':null)
    assert.equal(api.headers.Referer,'https://pan.baidu.com/disk/main')
  }
  assert.deepEqual(state.drive.downloadHeaders(cdn),{})
  assert.equal(state.calls.length,7)
})

test('audio playback and downloading continue to request the original file without a video lookup',async()=>{
  const audio={...video,path:'/清晨.MP3',server_filename:'清晨.MP3'}
  for(const playback of [true,false]) {
    const state=fixture([listing(audio),meta(audio,cdn),{...sample(),headers:{...sample().headers,'Content-Type':'audio/mpeg'}}])
    const result=await state.resolve(playback)
    assert.equal(result.bytes,audio.size)
    assert.equal(result.url,cdn)
    assert.equal(state.calls.some(r=>r.url.pathname==='/api/mediainfo'),false)
    assert.equal(state.calls.length,3)
  }
})

test('a video original requires a matching ID and exact length even on the alternate VideoURL route',async()=>{
  const state=fixture([listing(video),meta(video),{errno:31023},{http:400,errno:31023,error_code:31023,
    info:[{fs_id:'1',dlink:'https://invalid.example/ignored'},{fs_id:id,dlink:cdn}]},sample()])
  const result=await state.resolve()
  assert.equal(state.calls[2].url.searchParams.get('type'),'M3U8_FLV_264_480')
  const api=state.calls[3]
  assert.equal(api.url.searchParams.get('type'),'VideoURL')
  assert.equal(api.url.searchParams.get('fs_id'),id)
  assert.equal(api.url.searchParams.get('nom3u8'),'1')
  assert.equal(result.bytes,video.size)
  assert.deepEqual(result.headers,{'User-Agent':'netdisk','Accept-Encoding':'identity'})
  const changed=fixture([listing(video),meta(video),{errno:0,info:{fs_id:id,dlink:cdn}},sample(2048)])
  await assert.rejects(changed.resolve(),/大小|原件/)
  assert.equal(changed.calls.length,4)
})

test('the personal PCS dispatcher follows the same bounded GET as the reader and never carries Range into a transfer',async()=>{
  const link='https://d.pcs.baidu.com/rest/2.0/pcs/file?method=download&ticket=fixture'
  const state=fixture([listing(photo),meta({...photo,isdir:false},link),
    {http:302,headers:{location:'/file/photo?ticket=fixture'}},jpeg()])
  const result=await state.resolve()
  assert.equal(result.url,'https://d.pcs.baidu.com/file/photo?ticket=fixture')
  assert.equal(result.bytes,4096)
  assert.equal(result.headers.Range,undefined)
  for (const r of state.calls.slice(2)) {
    assert.equal(r.method,'GET')
    assert.equal(r.headers.Range,'bytes=0-1023')
    assert.equal(r.headers.Cookie,cookie)
  }
  for(const size of [4060,8000]) {
    const stale=fixture([listing(photo),meta(photo,link),sample(size)])
    await assert.rejects(stale.resolve(),/大小/)
    assert.deepEqual(stale.drive.downloadHeaders(link),{})
  }
})

test('only verified HTTPS replicas can be used after location: never replay a denied or inconsistent node',async()=>{
  const http='http://d.pcs.baidu.com/direct'
  const good=fixture([listing(photo),meta(photo),{urls:[{url:http}]},{http:200}])
  assert.equal((await good.resolve()).url,'https://d.pcs.baidu.com/direct')
  for(const answer of [{errno:-6},{http:403},{http:429},{errno:0,error_code:403,urls:[{url:cdn}]},
    {urls:[{url:cdn,disable_download:1}]},{urls:[{url:cdn,fs_id:'2'}]},{urls:[{url:cdn,encrypt:false}]},
    {urls:[{url:'http://d.pcs.baidu.com.attacker.invalid/photo'}]}]) {
    const state=fixture([listing(photo),meta(photo,http),answer,{http:200}])
    await assert.rejects(state.resolve())
    assert.equal(state.calls.length,3)
  }
})

test('a media request cannot replace the original path, downgrade credentials or turn a denial into a ticket',async()=>{
  for (const answer of [{http:401},{http:403},{http:429},{errno:-6},{errno:-9},{errno:31066},
    {http:400,errno:0},{errno:0,error_code:-6},{errno:133,success:false},{errno:133,disable_download:1},
    {errno:0,fs_id:'1'},{errno:0,info:{fs_id:id,fid:'2',dlink:cdn}},{errno:0,path:'/different'},
    {errno:0,info:{size:7000,dlink:cdn}},{errno:0,info:{dlink:cdn,isdir:true}},
    {errno:0,info:{fs_id:id,dlink:cdn,allow_download:0}},
    {errno:0,info:[{fs_id:id,dlink:cdn},{fs_id:id,dlink:dispatcher}]},
    {errno:0,dlink:'https://untrusted.invalid/video'},{errno:0,dlink:'https://pan.baidu.com/login'},
    {errno:0,dlink:'https://d.pcs.baidu.com/file?bduss=test'}]) {
    const form=answer.info ? answer : {dlink:cdn,...answer}
    const state=fixture([listing(video),meta(video,cdn),form,sample()])
    await assert.rejects(state.resolve(true))
    assert.equal(state.calls.length,3,JSON.stringify(answer))
    assert.deepEqual(state.drive.downloadHeaders(cdn),{})
  }
})

test('a video probe rejects a truncated body, HTML/JSON, badges, wrong range, downgrade, oversized reads and stale owners',async()=>{
  const ticket={errno:0,info:{fs_id:id,dlink:cdn}}
  for (const answer of [{http:302,headers:{location:'http://d.pcs.baidu.com/video'}},
    {http:302,headers:{Location:cdn,location:dispatcher}},{http:302,headers:{location:'//other.invalid'}},
    {http:403},{http:401},{http:429},{...sample(),chunks:[Buffer.alloc(1023)]},
    {...sample(),chunks:[Buffer.alloc(1025)]},{...sample(),chunks:[Buffer.alloc(1024),Buffer.from('x')]},
    {...sample(),chunks:[Buffer.from('<html>'.padEnd(1024))]},{...sample(),chunks:[Buffer.from('{"errno":-1}'.padEnd(1024))]},
    ...[{'Content-Encoding':'gzip'},{'Content-Type':'text/html'},{'Content-Range':'bytes 1-1024/4096'},
      {'Content-Range':'bytes 0-1023/10240'}].map(h=>({...sample(),headers:{...sample().headers,...h}})),
    s=>{s.version++;return {http:302,headers:{Location:dispatcher}}},s=>{s.version++;return sample()}]) {
    const state=fixture([listing(video),meta(video),ticket,answer])
    await assert.rejects(state.resolve(true))
    assert.equal(state.calls.length,4)
    assert.deepEqual(state.drive.downloadHeaders(cdn),{})
  }
})

test('a 429 on the Baidu personal video probe stops both playback and download without another lookup',async()=>{
  for(const playback of [true,false])for(const http of [401,403,429])for(const long of [false,true]){
    const chunks=long?[...sample().chunks,Buffer.from('x')]:[]
    const item=playback?video:{...video,size:999}
    const state=fixture([listing(item),meta(item,cdn),{errno:0,dlink:dispatcher},{http,chunks}])
    await assert.rejects(state.resolve(playback),error=>http===429 ? /过于频繁/.test(error.message) :
      !/过于频繁|登录已过期/.test(error.message))
    assert.equal(state.calls.length,4)
    assert.deepEqual(state.drive.downloadHeaders(dispatcher),{})
    assert.equal(state.opened,state.closed)
  }
})

test('a personal original that ignores Range keeps only the checked 1 KiB prefix on API 20+',async()=>{
  for(const api of [20,26])for(const item of [video,photo])for(const resolved of [true,false]) {
    const media=item===video
    const response=media?sample():jpeg()
    const chunks=resolved?[Buffer.concat([...response.chunks,...response.chunks,...response.chunks,...response.chunks])]:
      [...response.chunks,response.chunks[0]]
    const state=fixture([listing(item),meta(item,cdn),...(media?[{errno:0,dlink:cdn}]:[]),
      {http:200,headers:{'Content-Type':response.headers['Content-Type'],'Content-Length':[String(item.size)]},
        chunks,resolved}],api)
    const result=await state.resolve(media)
    assert.equal(result.bytes,item.size)
    assert.equal(result.url,cdn)
    assert.equal(state.cancelled,1)
    assert.equal(state.opened,state.closed)
    assert.equal(state.calls.at(-1).headers.Range,'bytes=0-1023')
    assert.equal(state.calls.length,media?4:3)
  }
})

test('a bounded 200 is checked per redirect hop and an old device still accepts an exact 206',async()=>{
  const original={http:200,headers:{'Content-Type':'video/mp4','Content-Length':'4096'},
    chunks:[...sample().chunks,Buffer.from('x')]}
  for(const response of [original,{...original,noHeaders:true},{...original,noStatus:true},sample()]){
    const old=response.http===206
    const state=fixture([listing(video),meta(video),{errno:0,dlink:dispatcher},
      {http:302,headers:{Location:[cdn]}},response],old?19:26)
    if(response.noHeaders||response.noStatus)await assert.rejects(state.resolve(true))
    else assert.equal((await state.resolve(true)).url,cdn)
    assert.equal(state.calls.length,5)
    assert.equal(state.opened,state.closed)
  }
})

test('a cancelled long response needs a single HTTP 200, exact identity, matching headers and a file prefix',async()=>{
  for (const item of [video,photo]) {
    const media=item===video
    const response=media?sample():jpeg()
    const headers={'Content-Type':response.headers['Content-Type'],'Content-Length':'4096'}
    for (const change of [{api:19},{http:206},{http:302},{noStatus:true},{noHeaders:true},
      {extraStatus:206},{extraHeaders:{'Content-Length':'4096'}},{failure:1007900028},{failure:1007900056},
      {afterCancel:s=>s.drive.close()},{afterCancel:s=>s.version++},
      {resolved:true,statusEvent:206},{resolved:true,headerEvent:{...headers,'Content-Length':'4095'}},
      {chunks:[...response.chunks,...response.chunks,...response.chunks,...response.chunks,Buffer.from('extra')],joined:true},
      ...['<html>login','{"error":"denied"}','#EXTM3U','\uFEFF  <!doctype html>'].map(prefix=>({
        chunks:[Buffer.concat([Buffer.from(prefix),...response.chunks])]})),
      ...[{'Content-Length':'4095'},{'Content-Length':'4097'},{'Content-Length':''},{'Content-Length':['4096','4096']},
        {'Content-Encoding':''},{'Content-Type':['video/mp4','text/html']},{'Content-Type':'video/mp4, text/html'},
        {'content-length':'4096'},{'Content-Encoding':'gzip'},{'Content-Range':'bytes 0-1023/4096'},
        {'Transfer-Encoding':'chunked'},{Location:cdn},{'Content-Type':'text/html'},
        {'Content-Type':'application/json'},{'Content-Type':'application/vnd.apple.mpegurl'}]
        .map(h=>({headers:{...headers,...h}}))]){
      const answer={http:200,headers,chunks:[...response.chunks,response.chunks[0]],...change}
      if(answer.joined)answer.chunks=[Buffer.concat(answer.chunks)]
      const state=fixture([listing(item),meta(item,cdn),...(media?[{errno:0,dlink:cdn}]:[]),answer],change.api)
      await assert.rejects(state.resolve(media))
      assert.deepEqual(state.drive.downloadHeaders(cdn),{})
      assert.equal(state.opened,state.closed)
      assert.equal(state.calls.length,media?4:3)
    }
  }
})

test('only the confirmed media API can supply a file after a playlist, the playlist itself never leaves the reader',async()=>{
  const manifest=Buffer.from('#EXTM3U\nhttps://invalid.example/media.ts')
  const state=fixture([listing(video),meta(video),{errno:0,dlink:dispatcher},
    {http:200,headers:{'Content-Length':String(manifest.length)},chunks:[manifest]},
    {errno:0,info:{fs_id:id,dlink:cdn}},sample()])
  const result=await state.resolve(true)
  assert.equal(state.calls[4].url.searchParams.get('type'),'VideoURL')
  assert.ok(state.calls.every(r=>r.url.hostname!=='invalid.example'))
  assert.equal(result.url,cdn)
  assert.equal(result.headers.Cookie,undefined)
})

test('a closed drive cancels all pending probes and rejects late tickets before reusing headers',async()=>{
  const gate=Promise.withResolvers()
  const ticket={errno:0,dlink:cdn}
  const state=fixture([listing(video),meta(video),ticket,()=>gate.promise,
    meta(video),ticket,()=>gate.promise])
  const [file]=await state.drive.list('0')
  const first=state.drive.direct(file)
  await tick()
  const second=state.drive.direct(file)
  await tick()
  state.drive.close()
  gate.resolve(sample())
  await Promise.all([assert.rejects(first),assert.rejects(second)])
  assert.equal(state.cancelled,2)
  assert.deepEqual(state.drive.downloadHeaders(cdn),{})
})

test('Office Open XML originals survive ignored ranges without allowing XML or HTML error payloads', async()=>{
  const types = {
    docx: 'wordprocessingml.document',
    xlsx: 'spreadsheetml.sheet',
    pptx: 'presentationml.presentation'
  }
  for (const [ext, type] of Object.entries(types)) {
    const item = {...photo, path: '/文档.'+ext, server_filename: '文档.'+ext}
    const original = 'application/vnd.openxmlformats-officedocument.' + type
    for (const mime of [original,'application/xml','application/problem+xml','text/html']) {
      const chunks = [Buffer.from([80,75,3,4]),Buffer.from(source).subarray(0,1100)]
      const state = fixture([listing(item),meta(item,cdn),
        {http:200,headers:{'Content-Type':mime,'Content-Length':'4096'},chunks}])
      if (mime === original) assert.equal((await state.resolve()).url,cdn)
      else await assert.rejects(state.resolve())
      assert.equal(state.cancelled,1)
      assert.equal(state.opened,state.closed)
    }
  }
})
