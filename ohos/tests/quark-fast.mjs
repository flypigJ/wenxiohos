import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import assert from 'node:assert/strict'

const code=['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/ContentLinks.ts',
  'cloud/drives/Protocol.ts','cloud/QuarkFast.ets','cloud/Personal.ets'].map(file=>
    readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
      .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const build=new Function('rcp','util','AccountStore','accountCookie',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn Personal')
const file={id:'chosen',folder:false,name:'测试文件.pdf',bytes:34567010,download:''}
const self='635632435644745455'
const cookie='__pus=offline; __puus=test; __puuid=device; other=notneeded'
const origin='https://std.drive.quark.cn/cdn/file'
const fast='https://fast.drive.quark.cn/cdn/file'
const metadata={fid:'chosen',size:file.bytes}
function fixture(existing=false){
  const s={active:true,requests:[],account:true,group:0,closes:0}
  const old={conversation_id:self,conversation_type:3,store_msg_id:'335657657657657891',
    extra:JSON.stringify({custom_extra:{file:metadata}})}
  const replies={
    list:{conversations:[{conversation_type:2,id:'friend'},{conv_type:3,conversation_id:self}]},
    messages:{msgs:existing?[old]:[]},send:{send_msg_list:[{conversation_id:self,conversation_type:3,
      store_msg_id:'newmsg',file:{fid:file.id}}]},grant:{token:'synthetic'},
    ticket:[{...metadata,download_url:fast}],ordinary:[{...metadata,download_url:origin}]
  }
  const Personal=build({
    Request:class {constructor(url,method,headers,body){
      this.url=new URL(url);this.method=method;this.headers=headers;this.body=JSON.parse(body)
    }},
    createSession(config){
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      return {async fetch(req){
        const url=req.url, body=req.body
        const step=url.pathname.endsWith('/msg/list')?'messages':url.pathname.endsWith('/conv/list')?'list':
          url.pathname.endsWith('/msg/batch_send')?'send':url.pathname.endsWith('/acquire_dl_token')?'grant':
          url.pathname.endsWith('/file/download')?(body.token?'ticket':'ordinary'):'bad'
        s.requests.push({step,...req})
        s.during?.(step)
        if(step==='bad'||s.fail===step)throw new Error('network with fixture URL')
        const value=s.reply?.(step)??{code:0,status:200,data:replies[step]}
        return {statusCode:s.status?.(step)??200,toString:()=>JSON.stringify(value).replace(/"(\d{18})"/g,'$1')}
      },cancel(){},close(){s.closes++}}
    }
  },{generateRandomUUID:()=>String(++s.group).padStart(8,'0')+'-dead-beef'},
    {watching:()=>()=>s.account},async()=>cookie)
  const drive=new Personal('quark',undefined,cookie)
  s.steps=()=>s.requests.map(r=>r.step)
  s.start=(create=true)=>drive.download(file,true,()=>s.active,create)
  return {s,drive,replies,old}
}

test('only an authenticated own thread can receive one selected file; large IDs are lossless',async()=>{
  const {s}=fixture()
  const result=await s.start()
  assert.deepEqual(s.steps(),['list','messages','send','grant','ticket'])
  assert.equal(result.fast,true)
  assert.equal(result.url,fast)
  assert.equal(result.bytes,file.bytes)
  assert.match(result.headers['User-Agent'],/Android/)
  assert.doesNotMatch(result.headers.Cookie,/device|other/)
  const [list,history,send,auth,last]=s.requests
  assert.equal(list.body.fetch_own_conversation,1)
  assert.equal(history.body.conversation_id,self)
  assert.equal(send.body.conversations.length,1)
  const dest=send.body.conversations[0]
  assert.equal(dest.conversation_type,3)
  assert.equal(dest.conversation_id,self)
  assert.deepEqual(dest.file_list.map(f=>[f.fid,f.content]),[[file.id,file.name]])
  assert.deepEqual(auth.body,{conversation_id:self,conversation_type:3,msg_id:'newmsg'})
  assert.deepEqual(last.body,{fids:[file.id],token:'synthetic'})
  for(const req of s.requests){
    assert.equal(req.method,'POST')
    assert.equal(req.url.origin,req===last?'https://drive-pc.quark.cn':'https://drive-social-api.quark.cn')
    assert.doesNotMatch(req.headers.Cookie,/other/)
    assert.match(req.headers['User-Agent'],/quark-cloud-drive\/3\.23\.1/)
  }
})

test('reuse a matching self record, including a quoted attachment, without writing any message',async()=>{
  const {s,replies,old}=fixture(true)
  replies.messages.msgs.unshift({...old,conversation_id:'friend',store_msg_id:'wrong'})
  assert.equal((await s.start()).url,fast)
  assert.deepEqual(s.steps(),['list','messages','grant','ticket'])
  assert.equal(s.requests[2].body.msg_id,'335657657657657891')
  const fresh=fixture()
  assert.equal((await fresh.s.start(false)).url,origin)
  assert.deepEqual(fresh.s.steps(),['list','messages','ordinary'])
  const disabled=fixture()
  assert.equal((await disabled.drive.download(file,false,()=>true)).url,origin)
  assert.deepEqual(disabled.s.steps(),['ordinary'])
})

test('missing, conflicting or ambiguous self conversations never choose a recipient',async()=>{
  for(const conversations of [[],[{conv_type:3}],[{conv_type:3,id:'0'}],[{conv_type:2,id:self}],
    [{conv_type:3,conversation_type:1,id:self}],[{conv_type:3,id:'a'},{conv_type:3,id:'b'}]]){
    const {s,replies}=fixture()
    replies.list={conversations}
    assert.equal((await s.start()).url,origin)
    assert.deepEqual(s.steps(),['list','ordinary'])
  }
})

test('quoted history, empty optional fields and a later valid record retain the authorized fast route',async()=>{
  for(const mode of ['extra','nested','history','historyItem','missingId','url','receipt','receiptId']){
    const create=mode.startsWith('receipt')
    const {s,replies,old}=fixture(!create)
    if(mode==='extra')old.extra=JSON.stringify(old.extra)
    if(mode==='nested')old.extra={custom_extra:JSON.stringify(JSON.stringify({file:JSON.stringify(metadata)}))}
    if(mode==='history')replies.messages=JSON.stringify(JSON.stringify(replies.messages))
    if(mode==='historyItem')replies.messages.msgs=[JSON.stringify(old)]
    if(mode==='missingId')replies.messages.msgs.unshift({...old,store_msg_id:''})
    if(mode==='url')Object.assign(replies.ticket[0],{download_url:'',url:fast})
    if(mode==='receipt')Object.assign(replies.send.send_msg_list[0],{store_msg_id:'',msg_id:'newmsg'})
    if(mode==='receiptId')Object.assign(replies.send.send_msg_list[0],{store_msg_id:'',msg_id:'',id:'newmsg'})
    const result=await s.start(create)
    assert.equal(result.url,fast,mode)
    assert.equal(result.fast,true)
    assert.deepEqual(s.steps(),create?['list','messages','send','grant','ticket']:['list','messages','grant','ticket'])
    assert.equal(s.requests.at(-2).body.msg_id,create?'newmsg':old.store_msg_id)
  }
})

test('nullable envelope metadata does not override an exact self attachment or authorize a foreign conversation',async()=>{
  for(const mode of ['history','receipt','ticket','conflict','foreign']){
    const {s,replies,old}=fixture(mode!=='receipt')
    if(mode==='history')Object.assign(old,{fid:null,conv_type:null})
    if(mode==='receipt')replies.send.send_msg_list[0].fid=null
    if(mode==='ticket')Object.assign(replies.ticket[0],{fid:null,file:{fid:file.id}})
    if(mode==='conflict')Object.assign(replies.ticket[0],{fid:null,file:{fid:'other'}})
    if(mode==='foreign')Object.assign(replies.list.conversations[1],{conversation_type:2})
    const result=await s.start()
    assert.equal(result.url,['conflict','foreign'].includes(mode)?origin:fast,mode)
    assert.equal(s.steps().filter(v=>v==='send').length,mode==='receipt'?1:0,mode)
  }
})

test('an explicit ban anywhere in the selected file history or receipt cannot be retried as an ordinary download',async()=>{
  for(const mode of ['row','payload','extra','custom','file','earlier','receipt','ticket']){
    const {s,replies,old}=fixture(mode!=='receipt')
    const blocked={...metadata,disable_download:1}
    if(mode==='row')old.can_download=false
    if(mode==='payload')old.file=blocked
    if(mode==='extra')old.extra={disableDownload:true,custom_extra:{file:metadata}}
    if(mode==='custom')old.extra={custom_extra:{downloadable:false,file:metadata}}
    if(mode==='file')old.extra=JSON.stringify(JSON.stringify({custom_extra:{file:blocked}}))
    if(mode==='earlier')replies.messages.msgs.push({...old,store_msg_id:'',canDownload:0})
    if(mode==='receipt')replies.send.send_msg_list[0].file=blocked
    if(mode==='ticket')replies.ticket[0].file=blocked
    await assert.rejects(s.start(),/不允许/,mode)
    assert.equal(s.steps().at(-1),mode==='receipt'?'send':mode==='ticket'?'ticket':'messages',mode)
  }
  const {s,replies,old}=fixture(true)
  replies.messages.msgs.unshift({...old,can_download:false,conversation_id:'foreign'},
    {...old,can_download:false,extra:{custom_extra:{file:{fid:'other'}}}})
  assert.equal((await s.start()).url,fast)
  assert.ok(!s.steps().includes('send'))
})

test('unusable own history never triggers a duplicate message, and invalid primary URLs do not fall through',async()=>{
  for(const mode of ['missing','tooDeep','invalidUrl','malformed','conflict','ambiguousType']){
    const {s,replies,old}=fixture(true)
    if(mode==='missing')old.store_msg_id=''
    if(mode==='tooDeep')old.extra=JSON.stringify(JSON.stringify(old.extra))
    if(mode==='invalidUrl')Object.assign(replies.ticket[0],{download_url:'https://wrong.example/invalid',url:fast})
    if(mode==='malformed')old.extra='{'
    if(mode==='conflict')old.file={fid:'foreign'}
    if(mode==='ambiguousType')old.conv_type=2
    assert.equal((await s.start()).url,origin,mode)
    assert.ok(!s.steps().includes('send'),mode)
  }
})

test('wrong conversations, malformed receipts, untrusted endpoints and wrong sizes fall back only to the ordinary original',async()=>{
  for(const change of [
    r=>r.send.send_msg_list[0].conversation_id='friend', r=>r.send.conversation_type=2,
    r=>Object.assign(r.send.send_msg_list[0],{store_msg_id:'invalid value',msg_id:'other'}),
    r=>r.send.send_msg_list[0].file.fid='foreign',r=>r.ticket[0].size++,r=>r.ticket[0].fid='other',
    r=>r.grant.token=null,r=>r.grant.token='bad\nvalue',r=>r.ticket.push({...r.ticket[0]}),
    r=>r.ticket[0].download_url='https://fast.drive.quark.cn.evil.invalid/file',
    r=>r.ticket[0].download_url='http://fast.drive.quark.cn/file',
    r=>r.ticket[0].download_url='https://other@fast.drive.quark.cn/file'
  ]){
    const {s,replies}=fixture()
    change(replies)
    const result=await s.start()
    assert.equal(result.fast,undefined)
    assert.equal(result.url,origin)
    assert.equal(s.steps().filter(x=>x==='send').length,1)
    assert.equal(s.steps().filter(x=>x==='ordinary').length,1)
  }
})

test('cancel, revocation, rate limits or an explicit file denial stop before fallback and never resend',async()=>{
  for(const step of ['list','messages','send','grant','ticket']){
    for(const change of ['active','account','401','403','429','denied']){
      const {s}=fixture()
      s.during=v=>{if(v===step&&['active','account'].includes(change))s[change]=false}
      s.status=v=>v===step&&/^\d+$/.test(change)?Number(change):200
      s.reply=v=>v===step&&change==='denied'?{code:0,status:200,can_download:false}:undefined
      await assert.rejects(s.start(),/停止|登录|允许|频繁/)
      assert.equal(s.steps().at(-1),step)
    }
  }
  const {s}=fixture()
  s.fail='send'
  assert.equal((await s.start()).url,origin)
  assert.deepEqual(s.steps(),['list','messages','send','ordinary'])
})
