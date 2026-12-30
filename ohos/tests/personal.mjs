// Offline fixtures for the native personal drive APIs. No web login or external requests.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['core/Links.ts', 'cloud/Files.ts', 'cloud/ContentLinks.ts', 'cloud/ShareCapabilities.ts', 'cloud/UcContent.ets', 'cloud/Personal.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('AccountStore', 'accountCookie', 'rcp', 'setTimeout', 'util',
  stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn Personal')
const file = { id: '42', name: 'demo.txt', folder: false, bytes: 10, grant: 'file-grant' }

function fixture(platform, data) {
  const calls = []
  const state = { value: 'fixture', reads: [], closed: 0 }
  const webview = { WebCookieManager: { async fetchCookie(url) { state.reads.push(url); return state.value } } }
  const rcp = {
    Request: class {
      constructor(url, method, headers, body) {
        this.url = new URL(url)
        this.method = method
        this.headers = headers
        this.body = body ? JSON.parse(body) : undefined
      }
    },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect, false)
      return {
        async fetch(req) {
          calls.push(req)
          const record = data.shift()
          assert.ok(record)
          if (record.ucProbe) {
            assert.equal(req.headers.Range,'bytes=0-0')
            req.destination(Uint8Array.of(0).buffer)
            return {statusCode:206,headers:{'Content-Range':'bytes 0-0/'+record.ucProbe}}
          }
          return { statusCode: record.http ?? 200, toString: () => JSON.stringify(record.envelope ??
            { status: record.statusCode ?? 200, data: record }) }
        },
        close() { state.closed++ }, cancel() {}
      }
    }
  }
  const Personal = build({watching:()=>()=>true}, webview.WebCookieManager.fetchCookie, rcp, fn => fn(),
    {Base64Helper:class {decodeSync(value){return Buffer.from(value,'base64')}}})
  return { account: new Personal(platform), calls, state }
}

for (const platform of ['quark','uc']) {
  test(platform+' validates a single login page, then reads the complete native root', async()=>{
    const size = platform === 'quark' ? 100 : 50
    const page = {list:Array.from({length:size}, (_, i) =>
      ({fid:String(i+1), file_name:'file-'+i, size:12, dir:0}))}
    const end = {list:[{fid:'last', file_name:'last.txt', size:7, dir:0}]}
    const {account,calls} = fixture(platform,[page,page,end])
    const first = await account.list('0',true)
    assert.equal(first.length,size)
    assert.equal(calls.length,1)
    assert.equal(account.loginPageSize,size)
    const files = await account.list('0')
    assert.equal(files.length,size+1)
    assert.equal(files.at(-1).id,'last')
    assert.deepEqual(calls.map(r=>r.url.searchParams.get('_page')),['1','1','2'])
    assert.ok(calls.every(r=>r.url.searchParams.get('_size')===String(size)))
    await assert.rejects(fixture(platform,[{list:[page.list[0],page.list[0]]}]).account.list('0',true),/目录已变化/)
  })

  test(platform+' rejects business errors, incomplete receipts and expired logins without replaying writes',async()=>{
    for(const envelope of [{status:200,code:41060,data:{}},{status:'200',code:'-1',data:{}},
      {status:200,code:null,data:{}},{status:200,code:false,data:{}},{status:200},{status:200,data:null},
      {status:200,code:0,data:'ok'},{status:400,code:0,data:{}},{status:200,code:0,success:false,data:{}}]){
      const {account,calls}=fixture(platform,[{envelope},{envelope}])
      await assert.rejects(account.remove([file]),e=>!/过期/.test(e.message))
      await assert.rejects(account.move([file],'folder'))
      assert.equal(calls.length,2)
    }
    for (const envelope of [{status:200,code:31001},{status:200,code:'31001'},{status:'401',code:0}]){
      const {account,calls}=fixture(platform,[{envelope}])
      await assert.rejects(account.list('0'),/登录已过期/)
      assert.equal(calls.length,1)
    }
    for (const reply of [{http:429},{envelope:{status:'429'}},{envelope:{status:200,code:429}}]){
      const {account,calls}=fixture(platform,[reply])
      await assert.rejects(account.list('0'),/请求过于频繁/)
      assert.equal(calls.length,1)
    }
    const data={list:[]}
    const {account}=fixture(platform,[{envelope:{status:200,code:41060,data}},{envelope:{code:'0',data}},
      {envelope:{status:'200',data}},{envelope:{status:200,code:0,data:{task_id:'t'}}},
      {envelope:{status:200,code:41060,data:{task_status:2}}}])
    await assert.rejects(account.list('0'))
    assert.deepEqual(await account.list('0'),[])
    assert.deepEqual(await account.list('0'),[])
    await assert.rejects(account.move([file],'folder'))
    for(const rows of [[{finish:true,task_status:'3'}],[{task_id:'a'},{status:'4',finished_at:12}],
      [{task_id:'a'},{task_id:'b',task_status:2}]]){
      const job=fixture(platform,rows)
      await assert.rejects(job.account.remove([file]))
      assert.equal(job.calls.filter(req=>req.method==='POST').length,1)
    }
    await fixture(platform,[{task_id:'a'},{task_status:'2'}]).account.move([file],'folder')
  })
}

test('Quark identifies the account and sends scoped requests even for reserved folder characters', async () => {
  const { account, calls, state } = fixture('quark', [{ nickname: 'Tester', total_capacity: 99 }, {
    list: [{ fid: '7', file_name: 'notes', dir: true }]
  }])
  await account.connect()
  assert.equal(account.name, 'Tester')
  assert.equal(account.total, 99)
  const items = await account.list('a&b=3')
  assert.equal(items.length, 1)
  assert.equal(items[0].folder, true)
  assert.equal(calls[1].url.searchParams.get('pdir_fid'), 'a&b=3')
  assert.ok(calls.every(request => request.url.origin === 'https://drive-pc.quark.cn' &&
    request.headers.Cookie === 'fixture' && request.headers.Origin === 'https://pan.quark.cn'))
  assert.deepEqual(state.reads, Array(4).fill('https://drive-pc.quark.cn/1/clouddrive/'))
  assert.equal(state.closed, 2)
})

test('A change of login, logout or panel dismissal stops subsequent mutations', async () => {
  const { account, state, calls } = fixture('uc', [{}])
  await account.connect()
  state.value = 'different'
  await assert.rejects(account.remove([file]), /变更/)
  state.value = ''
  await assert.rejects(account.move([file], 'new'), /登录/)
  account.close()
  await assert.rejects(account.writeName('', 'folder'), /取消/)
  assert.equal(calls.length, 1)
  assert.throws(() => fixture('unknown', []), /未接入/)
})

test('UC share waits for the final task and uses a private seven-day link', async () => {
  const { account, calls } = fixture('uc', [{ task_id: '1' }, { task_status: 2, share_id: 'x' }, { pwd_id: 'x', passcode: 'Z8f3' }])
  await assert.rejects(account.share(file, '12'), /四位/)
  assert.equal(await account.share(file, 'Z8f3'), 'https://drive.uc.cn/s/x 提取码：Z8f3')
  assert.equal(calls[0].body.expired_type, 3)
  assert.equal(calls[0].body.public_search, 0)
  assert.equal(calls[0].body.url_type, 2)
  assert.equal(calls[1].url.searchParams.get('task_id'), '1')
  assert.ok(calls.every(req => req.url.origin === 'https://pc-api.uc.cn'))
})

test('Rejects foreign share URLs, redirects and download responses for other files', async () => {
  for (const share_url of ['https://pan.quark.cn.example.org/s/a', 'http://pan.quark.cn/s/a', 'https://pan.quark.cn:3030/s/a']) {
    await assert.rejects(fixture('quark', [{ share_id: 'x' }, { share_url }]).account.share(file, 'ab12'), /域名/)
  }
  const { account, calls } = fixture('quark', [{ http: 302 }, [{ fid: '3', url: 'https://example.org/x' }],
    [{ fid: '42', download_url: 'https://example.org/item' }]])
  await assert.rejects(account.list(''), /有效/)
  await assert.rejects(account.direct(file), /直链/)
  assert.equal((await account.direct(file)).url, 'https://example.org/item')
  assert.equal(calls.length, 3)
})

test('Folder creation, rename and move preserve file IDs and reject invalid names', async () => {
  const { account, calls } = fixture('uc', [{ fid: '7' }, {}, {}])
  await assert.rejects(account.writeName('', ' .. '), /文件名/)
  await assert.rejects(account.writeName('', 'a/b'), /文件名/)
  await account.writeName('', ' first ')
  await account.writeName('', 'second', file)
  await account.move([file], '7')
  assert.equal(calls[0].body.pdir_fid, '0')
  assert.equal(calls[0].body.file_name, 'first')
  assert.deepEqual(calls[1].body, { fid: '42', file_name: 'second' })
  assert.equal(calls[2].body.to_pdir_fid, '7')
  assert.deepEqual(calls[2].body.filelist, ['42'])
})

test('Save requires matching share grants and surfaces failed async tasks', async () => {
  const { account, calls } = fixture('quark', [{ task_id: '1' }, { status: 3 }])
  await assert.rejects(account.saveBatch([file], '', 'id', 'parent'), /缺失/)
  await assert.rejects(account.saveBatch([file], 'token', 'id', 'parent'), /失败/)
  assert.equal(calls[0].body.to_pdir_fid, '0')
  assert.deepEqual(calls[0].body.fid_token_list, ['file-grant'])
  assert.deepEqual(calls[0].body.fid_list, ['42'])
})

test('Batch sharing issues one request with the selected identities only',async()=>{
  const {account,calls}=fixture('quark',[{share_id:'ok'},{share_url:'https://pan.quark.cn/s/ok'}])
  await assert.rejects(account.shareBatch([], 'ab12'),/选择/)
  await account.shareBatch([file,{...file,id:'43'}],'ab12')
  assert.deepEqual(calls[0].body.fid_list,['42','43'])
  assert.equal(calls.length,2)
})

test('UC public link uses pwd_id independently of the internal task share_id', async () => {
  for (const share_url of [undefined,'https://drive.uc.cn/s/public-id']) {
    const { account, calls } = fixture('uc', [
      {share_id:'internal-id'}, {pwd_id:'public-id', share_url, passcode:'a123'}
    ])
    assert.equal(await account.share(file, 'a123'), 'https://drive.uc.cn/s/public-id 提取码：a123')
    assert.equal(calls[1].body.share_id,'internal-id')
  }
})

test('share creation rejects conflicting server replies and never sends the write twice', async () => {
  for (const ack of [{share_id:'other'}, {pwd_id:'public',share_url:'https://pan.quark.cn/s/other'}, {passcode:'zzzz'},
    {expired_type:4}, {url_type:1}, {share_url:'https://pan.quark.cn/s/x?pwd=zzzz'}]) {
    const { account, calls } = fixture('quark', [{share_id:'x'},{pwd_id:'x',...ack}])
    await assert.rejects(account.share(file, 'ab12', 7), /未确认/)
    assert.equal(calls.length,2)
    assert.equal(calls.filter(req=>req.url.pathname.endsWith('/share')).length,1)
  }
  const {account,calls} = fixture('quark', [])
  await assert.rejects(account.shareBatch([file,file], 'ZK98'), /不同/)
  account.close()
  await assert.rejects(account.share(file, 'A1da'), /取消/)
  assert.equal(calls.length, 0)
})

test('batch saves preserve ID and grant pairs and require a task acknowledgement',async()=>{
  const {account,calls}=fixture('uc',[{task_id:'a'},{status:2},{}])
  const other={...file,id:'43',grant:'other'}
  await assert.rejects(account.saveBatch([file,file],'st','share','parent'),/不同/)
  await assert.rejects(account.saveBatch([file,{...other,grant:''}],'st','share','parent'),/缺失/)
  await account.saveBatch([other,file],'st','share','parent')
  assert.deepEqual(calls[0].body.fid_list,['43','42'])
  assert.deepEqual(calls[0].body.fid_token_list,['other','file-grant'])
  assert.equal(calls[0].body.pdir_fid,'parent')
  await assert.rejects(account.saveBatch([file],'st','share','parent'),/任务号/)
})
test('share expiry accepts only supported durations and explicitly selected long-lived links',async()=>{
  for(const [days,wire] of [[1,2],[7,3],[30,4],[0,1]]){
    const {account,calls}=fixture('quark',[{share_id:'x'},{pwd_id:'public'}])
    await assert.rejects(account.share(file,'Aa12',2),/期限/)
    await account.share(file,'Aa12',days)
    assert.equal(calls[0].body.expired_type,wire)
  }
})
test('Quark and UC public shares omit the passcode only on explicit choice, honoring the title and both replies',async()=>{
  for(const platform of ['quark','uc']){
    const {account,calls}=fixture(platform,[{share_id:'x'},{pwd_id:'public',url_type:1},
      {share_id:'y',url_type:2},{share_id:'z'},{pwd_id:'bad',passcode:'a123'}])
    const opts={access:'public',title:'自定义标题'}
    await assert.rejects(account.shareBatch([file],'',0))
    await assert.rejects(account.shareBatch([file],'aaaa',0,opts))
    assert.equal(calls.length,0)
    const result=await account.shareBatch([file],'',0,opts)
    assert.equal(result,'https://'+(platform==='uc'?'drive.uc.cn':'pan.quark.cn')+'/s/public')
    assert.equal(calls[0].body.title,opts.title)
    assert.equal(calls[0].body.expired_type,1)
    assert.equal(calls[0].body.url_type,1)
    assert.equal('passcode' in calls[0].body,false)
    if(platform==='uc')assert.equal(calls[0].body.public_search,0)
    await assert.rejects(account.shareBatch([file],'',0,opts),/未确认/)
    await assert.rejects(account.shareBatch([file],'',0,opts),/未确认/)
    assert.equal(calls.length,5)
  }
})
test('Batch move and deletion carry only the selection, reject self and duplicate ids', async () => {
  const {account,calls}=fixture('quark',[{},{}])
  const dir={id:'dir',folder:true,name:'docs'}
  await assert.rejects(account.move([dir,file],'dir'),/目标/)
  await assert.rejects(account.move([file,file],'dir'),/不同/)
  await assert.rejects(account.remove([]),/请选择/)
  assert.equal(calls.length,0)
  await account.move([dir,file],'target')
  await account.remove([file,dir])
  assert.deepEqual(calls[0].body,{action_type:1,to_pdir_fid:'target',filelist:['dir','42'],exclude_fids:[]})
  assert.deepEqual(calls[1].body.filelist,['42','dir'])
})
test('Explicit transfer uses a selected directory without requesting a direct download', async () => {
  const {account,calls}=fixture('uc',[{task_id:'1'},{status:2}])
  await account.saveBatch([file],'grant','share','source','','target')
  assert.equal(calls[0].body.to_pdir_fid,'target')
  assert.equal(calls[0].body.pdir_fid,'source')
  assert.equal(calls.length,2)
})

test('Personal media gets only the provider-specific headers and sanitized thumbnails', async () => {
  for(const [platform,domain,origin] of [['quark','quark.cn','https://pan.quark.cn'],['uc','uc.cn','https://drive.uc.cn']]){
    const cdn='https://cdn.'+domain+'/media'
    const {account,state}=fixture(platform,[{list:[{fid:'42',file_name:'image.jpg',thumbnail:cdn,dir:0,size:10},
      {fid:'43',file_name:'invalid.jpg',thumbnail:'https://cdn.'+domain+'/thumb?access_token=fixture',dir:0,size:1}]},
      [{fid:'42',download_url:cdn,size:10}], [{fid:'42',download_url:cdn,size:11}]])
    state.value='__pus=fixture; __puus=other; unneeded=omit'
    const [file,other]=await account.list('0')
    assert.equal(file.thumbnail,cdn)
    assert.equal(other.thumbnail,undefined)
    const {url,headers,bytes}=await account.direct(file)
    assert.equal(url,cdn)
    assert.equal(bytes,10)
    assert.equal(headers.Cookie,'__pus=fixture; __puus=other')
    assert.equal(headers.Origin,origin)
    assert.equal(headers.Referer,origin+'/')
    assert.deepEqual(account.downloadHeaders('https://cdn.'+domain+'.example.org/media'),{})
    await assert.rejects(account.direct(file),/匹配/)
    account.close()
    assert.deepEqual(account.downloadHeaders(cdn),{})
  }
})

test('read-only space selections fail before any mutation is sent',async()=>{
  const {account,calls}=fixture('quark',[])
  const locked={...file,readOnly:true,spaceId:'@sample:home'}
  await assert.rejects(account.writeName('0','new.txt',locked),/浏览/)
  await assert.rejects(account.remove([locked]),/浏览/)
  await assert.rejects(account.move([file,locked],'99'),/浏览/)
  await assert.rejects(account.shareBatch([locked],'xY10'),/空间/)
  assert.deepEqual(calls,[])
})

test('creating a link never substitutes a private share_id for an unconfirmed public URL', async () => {
  for (const ack of [{},{passcode:'ab12'},{pwd_id:'link',url_type:1}]) {
    const {account,calls}=fixture('uc',[{share_id:'private'},ack])
    await assert.rejects(account.share(file,'ab12'),/未确认/)
    assert.equal(calls.length,2)
  }
  const {account,calls}=fixture('quark',[{share_id:'private',expired_type:4},{pwd_id:'public'}])
  await assert.rejects(account.share(file,'ab12',7),/未确认/)
  assert.ok(calls.length<=2)
})

test('changing account while waiting for a response invalidates the original result',async()=>{
  const {account,state}=fixture('quark',[{get list(){state.value='changed';return []}}])
  await assert.rejects(account.list('0'),/变更/)
})

test('UC metadata retains a complete original checksum while Quark and folders never supply it',async()=>{
  const digest='1234567890abcdef1234567890abcdef'
  for(const platform of ['uc','quark']){
    const {account}=fixture(platform,[{list:[
      {fid:'1',fname:'report.txt',fsize:'16',modify_time:1780000000,md5:digest.toUpperCase()},
      {fid:'2',file_name:'folder',dir:true,md5:digest},
      {fid:'3',file_name:'error.txt',size:3,md5:[digest]}
    ]}])
    const rows=await account.list('0')
    assert.equal(rows[0].bytes,16)
    assert.equal(rows[0].name,'report.txt')
    assert.equal(rows[0].modified,1780000000000)
    assert.deepEqual(rows.map(f=>f.md5),[platform==='uc'?digest:undefined,undefined,undefined])
  }
})

test('personal UC listings reject stale parent identities, preserve root aliases and discard conflicting sizes',async()=>{
  const file={fid:'100',file_name:'fixture',size:20,md5:'a'.repeat(32)}
  for(const pdir_fid of ['elsewhere',null,0,'']){
    const {account}=fixture('uc',[{list:[{...file,pdir_fid}]}])
    await assert.rejects(account.list('requested'),/目录已变化/)
  }
  for(const pdir_fid of [0,'','0']){
    const {account}=fixture('uc',[{list:[{...file,pdir_fid,fsize:45}]}])
    assert.equal((await account.list('0'))[0].md5,undefined)
  }
})

test('Quark and UC never pass a partial or ambiguous directory to a folder copy',async()=>{
  for(const platform of ['quark','uc']){
    const first=Array.from({length:platform==='quark'?100:50},(_,i)=>({fid:String(i+1),file_name:'file-'+i}))
    for(const next of [[{}],[first[0]],first,[{...first[0],dir:true}]]){
      const {account}=fixture(platform,[{list:first},{list:next}])
      await assert.rejects(account.list('0'),/已变化/)
    }
  }
})

test('personal Quark and UC tickets require an unambiguous match and never invent lengths', async () => {
  for (const platform of ['quark','uc']) {
    const url='https://cdn.'+platform+'.cn/download'
    const entry={fid:'42',url,size:'330543057'}
    const target={...file,bytes:0,exactBytes:false}
    for(const data of [[entry],[{...entry,fid:'other'},entry],[{url,fsize:330543057}]]){
      const {account}=fixture(platform,[data])
      const ticket=await account.direct(target)
      assert.equal(ticket.bytes,330543057)
      assert.equal(ticket.url,url)
      assert.equal(target.bytes,0)
    }
    const other={...entry,url:url+'-other'}
    for(const data of [[entry,other],[other,entry],[{...entry,dir:'1'}],[{...entry,size:1.5}],
      [{...entry,size:true}],[{...entry,fsize:10}],[{...entry,size:'1e3'}]]) {
      await assert.rejects(fixture(platform,[data]).account.direct(target),/匹配/)
    }
    const [unknown,empty,folder]=await fixture(platform,[{list:[
      {fid:'42',file_name:'a'},{fid:'43',file_name:'b',size:'0'},{fid:'44',file_name:'c',isdir:'1'}
    ]}]).account.list('0')
    assert.equal(unknown.exactBytes,false)
    assert.equal(empty.exactBytes,true)
    assert.equal(folder.folder,true)
    await assert.rejects(fixture(platform,[[{...entry,fid:empty.id}]]).account.direct(empty),/匹配/)
  }
})

test('UC checks full original checksums while Quark IDs do not count as file checksums',async()=>{
  const digest='abcdef0123456789'.repeat(2)
  const item={...file,md5:digest}
  const entry={fid:'42',size:10,url:'https://cdn.uc.cn/download'}
  for(const md5 of [0,null,undefined,'N/A',digest.toUpperCase(),'MD5: "'+digest+'"',Buffer.from(digest,'hex').toString('base64')]){
    const {account}=fixture('uc',[[{...entry,md5}],{ucProbe:entry.size}])
    assert.equal((await account.direct(item)).url,entry.url)
  }
  for(const md5 of ['0'.repeat(32),'XXX',[digest],digest+'A']){
    await assert.rejects(fixture('uc',[[{...entry,md5}]]).account.direct(item),/校验值/)
    assert.equal((await fixture('quark',[[{...entry,md5}]]).account.direct(item)).url,entry.url)
  }
})
