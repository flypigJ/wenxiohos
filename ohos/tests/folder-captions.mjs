import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { parseCaptions } from '../entry/src/main/ets/media/MediaFormat.ts'

const file = name => readFileSync(new URL('../entry/src/main/ets/media/'+name,import.meta.url),'utf8')
const preview = file('Preview.ets')
const code = [file('MediaFormat.ts'), file('OnlineReader.ets'), file('FolderCaptions.ets'),
  preview.slice(preview.indexOf('export function decodeBytes'), preview.indexOf('export async function readBytes'))]
  .join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
const load = new Function('rcp','util','setInterval','clearInterval',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {FolderCaptions,captionMatches}')
const util = {TextDecoder:{create:encoding=>({decodeToString:bytes=>new TextDecoder(encoding).decode(bytes)})}}
const active = () => true
const flush = () => new Promise(done=>setImmediate(done))
const cap = 8*1024*1024
const srt = Buffer.from('1\n00:00:01,000 --> 00:00:02,500\n<i>示例</i>\n\n')
const vtt = Buffer.from('\ufeffWEBVTT\r\n\r\n00:03.000 --> 00:05.000 line:50%\r\nsecond\r\n','utf16le')
const ticket = (id,bytes) => ({url:'https://media.test/'+id+'?private=fixture',
  headers:{Cookie:'synthetic='+id,Host:'ignored',Range:'ignored'},bytes})

function fixture(handler) {
  const requests=[],sessions=[],cancelled=[],timers=new Set()
  let closed=0
  const rcp={
    Request:class {constructor(url,method,headers){Object.assign(this,{url,method,headers})}},
    createSession(opts) {
      sessions.push(opts)
      return {
        async fetch(req){requests.push(req);return handler(req)},
        cancel(req){cancelled.push(req)},close(){closed++}
      }
    }
  }
  const { FolderCaptions }=load(rcp,util,fn=>{timers.add(fn);return fn},fn=>timers.delete(fn))
  return {captions:new FolderCaptions(),requests,sessions,cancelled,timers,closed:()=>closed,
    tick(){for(const fn of timers)fn()}}
}

function reply(req,data=srt,type='application/x-subrip') {
  for(const part of [data.subarray(0,3),data.subarray(3)]) req.destination(Uint8Array.from(part).buffer)
  return {statusCode:200,headers:{'Content-Type':type,'Content-Length':String(data.length)}}
}

test('caption matching keeps episode numbers and title words while ignoring language and release labels',()=>{
  const {captionMatches:match}=load()
  for(const [video,subtitle] of [
    ['Show.S01E02.1080p.mkv','Show.S01E02.zh-cn.srt'],
    ['Show.S01E02.WEB-DL.x265.mkv','SHOW S01E02 [ENG].VTT'],
    ['连续剧 第02集.mp4','连续剧 第02集【简体中文】.srt'],
    ['Movie.02.mkv','Movie.02.en.forced.srt'],
    ['Video.mkv','Video.vtt'],['短片','短片.zh-Hans.srt'],['Film.mp4','Film.zh.ass'],
    ['Show.02.mp4','Show.chs.02.srt'],['Film.mp4','Film.1080p.srt'],['Film.mp4','Film.WEB-DL.srt'],
    ['歌曲 #01.mp3','歌曲 #01.简体.srt'],['谁？Who?.mp4','谁？Who?.en.vtt']
  ]) assert.equal(match(video,subtitle),true,subtitle)
  for(const [video,subtitle] of [
    ['Show.S01E02.1080p.mkv','Show.S01E03.zh-cn.srt'],['Show.02.mkv','Show.01.srt'],
    ['Show.01.mp4','Show.010.zh.srt'],['Show.01.mp4','Show.zh.srt'],['Show.mp4','Show 01.vtt'],
    ['剧 第八集.mkv','剧 第九集 简中.srt'],['Film.mp4','Film.trailer.en.srt'],
    ['Show.S01E01.mp4','Show.S02E01.srt'],
    ['Film.mp4','Film.vtt.tmp'],['Film.mp4','Film.vtt?x'],
    ['../Film.mp4','../Film.srt'],['Film.mp4','..\\Film.srt'],['Film.mp4','Film%2Fzh.vtt'],
    ['The English.mp4','The.srt'],['.mp4','.srt'],['','movie.srt'],
    ['歌 #01.mp3','歌 #02.srt'],['Clip.mkv',{}]
  ]) assert.equal(match(video,subtitle),false,subtitle)
})

test('each explicit selection renews one HTTPS object and decodes UTF-8 SRT or UTF-16 WebVTT without redirects',async()=>{
  const f=fixture(req=>req.url.includes('/first')?reply(req):reply(req,vtt,'text/vtt; charset=utf-16le'))
  assert.equal(f.sessions.length,0)
  const get = (id,bytes) => f.captions.load(async current=>{
    assert.equal(current(),true)
    return ticket(id,bytes)
  },active,bytes)
  assert.deepEqual(await get('first',srt.length),[{start:1000,end:2500,text:'示例'}])
  assert.deepEqual(await get('second',0),[{start:3000,end:5000,text:'second'}])
  assert.deepEqual(f.requests.map(r=>r.headers.Cookie),['synthetic=first','synthetic=second'])
  assert.ok(f.sessions.every(s=>s.requestConfiguration.transfer.autoRedirect===false))
  assert.ok(f.requests.every(r=>r.method==='GET'&&!r.headers.Range&&!r.headers.Host))
  assert.equal(f.closed(),2)
  assert.equal(f.timers.size,0)
})

test('SSA/ASS consumes only event dialogue as plain text, stripping tags and ignoring drawing, fonts and scripts', () => {
  const lines = ['[Script Info]', 'Title: ignored', '[Fonts]', 'fontname: ignored',
    'Dialogue: 0,0:00:01.00,0:00:02.00,x,x,0,0,0,,ignored', '[Events]',
    'Format: Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text',
    'Dialogue: Marked=0,0:00:02.00,0:00:04.25,D,N,0,0,0,,{\\i1}a,b{\\i0}\\NC\\hD',
    'Dialogue: 0,0:00:01.12,0:00:02.00,D,N,0,0,0,,{\\an8}<b>X</b>',
    'Dialogue: 0,0:00:04.00,0:00:05.00,D,N,0,0,0,,{\\p1}m 1 1 l 3 3{\\p0}',
    'Dialogue: 0,0:00:04.00,0:00:05.00,D,N,0,0,0,,<script>ignored</script>',
    'Comment: 0,0:00:04.00,0:00:05.00,D,N,0,0,0,,ignored',
    'Command: 0,0:00:04.00,0:00:05.00,D,N,0,0,0,,ignored',
    'Format: End, Start, Text', 'Dialogue: 0:00:06.10,0:00:05.123,Y',
    'Dialogue: 0:00:00.01,0:00:05.123,ignored',
    '[Graphics]', 'Dialogue: 0:00:07.10,0:00:06.123,ignored']
  assert.deepEqual(parseCaptions('\ufeff' + lines.join('\r\n')), [
    { start:1120, end:2000, text:'X' }, { start:2000, end:4250, text:'a,b\nC D' },
    { start:5123, end:6100, text:'Y' }])
  assert.deepEqual(parseCaptions('[Events]\nFormat: Start, End, Text, Effect\nDialogue: 0:00:01.0,0:00:02.0,X,Y'), [])
  assert.deepEqual(parseCaptions('[Events]\nDialogue: 0,0:00:01.0,0:00:02.0,D,N,0,0,0,,{\\p1}x'), [])
  assert.deepEqual(parseCaptions('WEBVTT\n\nNOTE\n00:01.00 --> 00:02.00\nignored\n\n00:03.00 --> 00:05.00\nok'),
    [{start:3000,end:5000,text:'ok'}])
})

test('check both declared sizes and streamed bytes before accepting up to exactly 8 MiB',async()=>{
  let renewals=0
  const f=fixture(req=>reply(req,Buffer.concat([srt,Buffer.alloc(cap-srt.length,32)])))
  for(const n of [cap+1,-1,NaN,1.5]) {
    await assert.rejects(f.captions.load(async()=>{renewals++;return ticket('big',n)},active,n),/超过|变化/)
  }
  assert.equal(renewals,0)
  await assert.rejects(f.captions.load(async()=>ticket('big',cap+1),active,0),/超过/)
  await assert.rejects(f.captions.load(async()=>ticket('changed',32),active,31),/变化/)
  assert.equal(f.sessions.length,0)
  assert.equal((await f.captions.load(async()=>ticket('ok',cap),active,cap))[0].text,'示例')
  const oversized=fixture(req=>reply(req,Buffer.alloc(cap+1)))
  await assert.rejects(oversized.captions.load(async()=>ticket('large',0),active,0),/超过/)
  assert.equal(oversized.cancelled.length,1)
  assert.equal(oversized.closed(),1)
  const short=fixture(req=>reply(req))
  await assert.rejects(short.captions.load(async()=>ticket('short',srt.length+1),active,0),/变化/)
})

test('renewal, login and invalid body failures are sanitized and never substitute another object',async()=>{
  const f=fixture()
  const safe=e=>!(/https?:|fixture|synthetic|Cookie/i.test(e.message))
  for(const get of [async()=>{throw Error('https://fixture.test/ Cookie')},
    async()=>({...ticket('clear',0),url:'http://fixture.test/'}),async()=>({url:'file:///data/fixture.srt',headers:{},bytes:0})]){
    await assert.rejects(f.captions.load(get,active,0),safe)
  }
  assert.equal(f.sessions.length,0)
  for(const handler of [
    ()=>({statusCode:302,headers:{location:'https://fixture.test/next'}}),
    ()=>({statusCode:401,headers:{}}),()=>{throw Error('synthetic private Cookie')},
    req=>reply(req,srt,'text/html'),req=>reply(req,Buffer.from('<html>\n'+srt)),
    req=>reply(req,Buffer.from('{"code":401}\n'+srt)),
    req=>reply(req,Buffer.from('bad subtitle')),req=>reply(req,Buffer.from('00:01.000 --> 00:02.000\n<i></i>'))
  ]){
    const g=fixture(handler)
    await assert.rejects(g.captions.load(async()=>ticket('private',0),active,0),safe)
    assert.equal(g.requests.length,1)
    assert.equal(g.closed(),1)
  }
})

test('selection changes, closure and revoked accounts cancel pending grants, including providers that reply late',async()=>{
  for(const mode of ['new','close','revoked']){
    const f=fixture(req=>reply(req))
    let allowed=true,release,valid,count=0
    const pending=f.captions.load((current,register)=>new Promise(done=>{
      valid=current
      release=done
      register(()=>{count++})
    }),()=>allowed,srt.length)
    const stopped=assert.rejects(pending,/cancelled/)
    if(mode==='new')assert.equal((await f.captions.load(async()=>ticket('chosen',srt.length),active,srt.length)).length,1)
    if(mode==='close')f.captions.close()
    if(mode==='revoked'){allowed=false;f.tick()}
    await stopped
    assert.equal(count,1)
    assert.equal(valid(),false)
    release(ticket('expired',srt.length))
    await flush()
    assert.ok(f.requests.every(r=>r.url.includes('/chosen')))
    assert.equal(f.timers.size,0)
    f.captions.close()
    await assert.rejects(f.captions.load(async()=>{assert.fail('closed resolver')},active,0),/cancelled/)
  }
})

test('once the resolver observes a revoked grant, a later login cannot revive that selection',async()=>{
  const f=fixture(req=>reply(req))
  let allowed=true
  const task=f.captions.load(async current=>{
    allowed=false
    assert.equal(current(),false)
    allowed=true
    return ticket('old',srt.length)
  },()=>allowed,srt.length)
  await assert.rejects(task,/cancelled/)
  assert.equal(f.sessions.length,0)
  assert.equal(f.timers.size,0)
})

test('a pending body is closed on a newer selection, closure or revoked account and never replaces current cues',async()=>{
  for(const mode of ['new','close','revoked']){
    let allowed=true,finish
    const f=fixture(req=>req.url.includes('/old')?new Promise(done=>{finish=()=>done(reply(req))}):reply(req,vtt,'text/vtt'))
    const pending=f.captions.load(async()=>ticket('old',srt.length),()=>allowed,srt.length)
    const stopped=assert.rejects(pending,/cancelled/)
    await flush()
    if(mode==='new')assert.equal((await f.captions.load(async()=>ticket('chosen',0),active,0))[0].text,'second')
    if(mode==='close')f.captions.close()
    if(mode==='revoked'){allowed=false;f.tick()}
    await stopped
    assert.deepEqual(f.cancelled,[f.requests[0]])
    assert.equal(f.closed(),mode==='new'?2:1)
    finish()
    await flush()
    assert.equal(f.timers.size,0)
  }
})

test('a subtitle copy is released after its read, including cancellation, an invalid ticket and failed parsing', async()=>{
  for (const mode of ['normal','bad-length','bad-url','invalid','cancel']) {
    let freed=0, live=true
    const s=fixture(req=>{
      assert.equal(freed,0)
      if(mode==='invalid') return reply(req,Buffer.from('not a subtitle'))
      return reply(req)
    })
    const read=s.captions.load(async()=>{
      const issued=ticket('lease',mode==='bad-length'?1:srt.length)
      if(mode==='bad-url') issued.url='http://media.test/failed'
      if(mode==='cancel') live=false
      return {...issued,release:()=>freed++}
    },()=>live,srt.length)
    if(mode==='normal') assert.equal((await read).length,1)
    else await assert.rejects(read)
    assert.equal(freed,1,mode)
  }
})
