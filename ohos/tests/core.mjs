// Run the production parser and provider code with synthetic, offline responses.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { createHash } from 'node:crypto'
const source = 'function canList(id) {return false}\n' + ['core/Providers.ts', 'core/Links.ts', 'cloud/Files.ts', 'cloud/Capabilities.ts', 'cloud/ContentLinks.ts', 'cloud/ShareSession.ets','core/Library.ets']
  .map(f => readFileSync(new URL('../entry/src/main/ets/'+f,import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const load = new Function('http','fs','picker','preferences','hash','util','rcp','accountCookie','Secrets',
  stripTypeScriptTypes(source,{ mode: 'transform' }) + '\nreturn { parseLinks, publicHistory, libraryLink, correctShareCode, displayUrl, providers, filterFiles, fileTime, ShareSession, Library }')
const {parseLinks,publicHistory,providers,filterFiles} = load()
test('domain boundaries, aliases, mixed pasted shares and distinct passcodes', () => {
  assert.equal(providers.length,17)
  for(const p of providers) for(const host of p.hosts) {
    const [link] = parseLinks('https://'+host+'/s/abc')
    assert.equal(link.platform, p.id)
  }
  const links = parseLinks('一起看 pan.baidu.com/s/one 提取码：2xQC ， https://pan.quark.cn/s/two?pwd=0123。\nhttps://www.123684.com/s/ABC')
  assert.deepEqual(links.map(v=>[v.platform,v.code]),[['baidu','2xQC'],['quark','0123'],['pan123','']])
  assert.equal(parseLinks('https://pan.baidu.com.evil.invalid/s/a')[0].platform,'direct')
  assert.equal(parseLinks('https://a:b@example.com/x').length,0)
  assert.equal(parseLinks('file:///private').length,0)
})
test('do not rewrite signed downloads, duplicate shares, links with unicode separators or external schemes',()=>{
  const signed = 'https://cdn.example.org/p%20q.mp4?z=1&sig=Q%2fZ&x=2'
  assert.equal(parseLinks(signed)[0].url,signed)
  assert.equal(publicHistory(parseLinks(signed)[0]),false)
  assert.equal(publicHistory(parseLinks('https://pan.quark.cn/s/q?pwd=e3')[0]),false)
  const raw = 'https://删pan.quark.cn/删s/one\nhttps://pan.quark.cn/s/one 提取码: 34fe'
  assert.deepEqual(parseLinks(raw).map(v=>v.code),['34fe'])
  assert.deepEqual(parseLinks('magnet:?xt=urn:btih:'+'a'.repeat(40)+'\ned2k://|file|x|20|'+'1'.repeat(32)+'|/').map(v=>v.platform),['magnet','ed2k'])
  for (const url of ['https://github.com/example/repo/releases/download/v1/x.zip','https://github.com/z7786/wenxi',
    'https://raw.githubusercontent.com/example/repo/main/file','https://codeload.github.com/example/repo/zip/main']) {
    assert.deepEqual(parseLinks(url),[])
    assert.equal(load().libraryLink({platform:'github',url,name:'test',code:'',label:'GitHub'}),undefined)
  }
})
test('public fragment routes retain their IDs while credentials and untrusted paths are never stored',()=>{
  const {libraryLink,displayUrl}=load()
  const mobile='https://yun.139.com/shareweb/#/w/i/share'
  const plane='https://www.feijipan.com/#/s/Share123'
  for(const url of [mobile,plane,'https://feijipan.com/#/s/A123/','https://www.feijipan.com#/s/Share123',
    'https://caiyun.139.com/shareweb/#/m/i?AbC9']) {
    const [link]=parseLinks(url+' 提取码：Ax12')
    assert.equal(publicHistory(link),true,url)
    assert.equal(libraryLink(link).url,url)
    assert.equal(displayUrl(url),url.slice(8))
    assert.equal(link.code,'Ax12')
    assert.equal(publicHistory({...link,platform:'baidu'}),false)
  }
  const [coded]=parseLinks(plane+'?code=Ax12')
  assert.equal(coded.code,'Ax12')
  assert.equal(publicHistory(coded),false)
  assert.equal(displayUrl(coded.url),plane.slice(8))
  assert.equal(libraryLink(coded).url,plane)
  assert.equal(libraryLink({...coded,code:'X456'}),undefined)
  for(const [address,clean] of [[mobile+'?passcode=m123',mobile],[mobile+'?pwd=m123',mobile],
    ['https://caiyun.139.com/m/i?Mobile123&pass=m123','https://caiyun.139.com/m/i?Mobile123']]) {
    const [item]=parseLinks(address+' 提取码：wrong')
    assert.equal(publicHistory(item),false)
    assert.equal(item.code,'m123')
    assert.equal(libraryLink(item).url,clean)
    assert.equal(displayUrl(address),clean.slice(8))
  }
  for(const url of [mobile,plane]) {
    const [link]=parseLinks(url)
    for(const bad of [url+'#token=secret',url+'?token=secret',url+'?token=secret&pwd=Ax12',url+'?code=Ax12&key=private',
      url+'%3ftoken%3Dprivate',url+'#pwd=Ax12',url+'/../private',url+'%2Fextra',url+';password=private',
      url.replace('https://','http://'),url.replace('https://','https://user:private@'),
      url.replace('.com/','.com:8443/'),url.replace('.com/','.com.evil.invalid/'),
      url.replace('/#/','/private/#/'),url.replace('/#/','/?token=private#/'),url.replace('#/','#//')]) {
      const item={...link,url:bad,code:'Ax12'}
      assert.equal(publicHistory(item),false,bad)
      assert.equal(libraryLink(item),undefined,bad)
      assert.doesNotMatch(displayUrl(bad),/secret|Ax12|token=|user:private/)
    }
  }
  for(const url of ['https://www.feijipan.com/#/s/abc','https://www.feijipan.com/#/s/'+'x'.repeat(65),
    'https://api.feijipan.com/#/s/Share123','https://yun.139.com/shareweb/#/m/i?linkID=share',
    'https://yun.139.com/shareweb/#/w/i/','https://pan.quark.cn/#/s/Share123',
    'https://yun.139.com/m/i?Mobile123?pwd=m123','https://yun.139.com/shareweb/#/w/i/share&pwd=m123',
    'https://yun.139.com/shareweb/%23/w/i/share%3Ftoken=private']) {
    assert.equal(libraryLink(parseLinks(url)[0]),undefined,url)
  }
})

test('local sort and directory priority',()=>{
  const rows = [{name:'a',bytes:1,folder:false},{name:'b',bytes:3,folder:false},{name:'c',bytes:0,folder:true}]
  assert.deepEqual(filterFiles(rows,'','大小',true).map(i=>i.name),['c','b','a'])
  assert.equal(filterFiles(rows,'B','名称',false)[0].name,'b')
  assert.equal(rows[0].name,'a')
})
function mock(values,webview) {
  const calls = []
  const http = {RequestMethod:{POST:1,GET:0},HttpDataType:{STRING:0},createHttp(){
    return {destroy(){},request:async(url,options)=>{
      calls.push({url,options})
      if(!values.length) throw Error('Unexpected request')
      return {responseCode:200,result:JSON.stringify(values.shift())}
    }}
  }}
  const rcp = {
    Request: class { constructor(url,method,header,extraData){Object.assign(this,{url,method,header,extraData})} },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},cancel(){},async fetch(req){
        calls.push({url:req.url,options:req})
        const value=values.shift()
        assert.ok(value)
        return {statusCode:value.responseCode ?? 200,cookies:value.cookies,toString:()=>JSON.stringify(value)}
      }}
    }
  }
  return {...load(http,null,null,null,null,null,rcp,webview?.WebCookieManager?.fetchCookie ?? (async()=>'')),calls}
}
test('Quark and UC use different origins, support nested directory and never attach account cookies',async()=>{
  for(const [host,endpoint] of [['pan.quark.cn','share/sharepage/detail'],['drive.uc.cn','transfer_share/detail']]){
    const {ShareSession,calls} = mock([{data:{stoken:'s/+='}},{data:{list:[{fid:'1',dir:1,file_name:'dir'}]}},{data:{detail_info:{list:[]}}}])
    const session = new ShareSession(parseLinks('https://'+host+'/s/A 提取码: 1234')[0])
    assert.equal((await session.list(''))[0].folder,true)
    assert.deepEqual(await session.list('1'),[])
    assert.equal(JSON.parse(calls[0].options.extraData).passcode,'1234')
    assert.ok(calls[1].url.includes(endpoint))
    assert.ok(calls[2].url.includes('pdir_fid=1'))
    assert.ok(calls[2].url.includes('stoken=s%2F%2B%3D'))
    assert.ok(calls.every(c=>!c.options.header.Cookie))
    session.cancel()
    await assert.rejects(session.list('1'))
  }
})
test('Quark and UC apply a later page transfer denial to earlier rows without blocking direct download',async()=>{
  for (const [domain,limit] of [['quark.cn',100],['uc.cn',50]]) {
    const link=parseLinks('https://pan.'+domain+'/s/item')[0]
    const file={fid:'file',file_name:'original.bin',size:9,share_fid_token:'grant'}
    const first=[file,...Array.from({length:limit-1},(_,i)=>({fid:'d'+i,dir:1,file_name:'dir'+i}))]
    const last={...file,fid:'last'}
    const direct={fid:file.fid,size:file.size,download_url:'https://cdn.'+domain+'/original'}
    for(const finalPage of [{can_transfer:false,data:{list:[last]}},
      {data:{detail_info:{allowSave:false,list:[last]}}}]) {
      const {ShareSession,calls}=mock([{data:{stoken:'token'}},{data:{list:first}},finalPage,{data:[direct]}])
      const session=new ShareSession(link)
      const rows=await session.list('')
      assert.equal(rows.length,limit+1)
      assert.ok(rows.every(row=>row.restoreBlocked&&!row.downloadBlocked),domain)
      assert.equal((await session.direct(rows[0])).url,direct.download_url)
      assert.equal(calls.length,4)
    }
    const {ShareSession}=mock([{data:{stoken:'token'}},{data:{list:first}},{data:{list:[{...last,can_save:false}]}}])
    const rows=await new ShareSession(link).list('')
    assert.ok(!rows[0].restoreBlocked)
    assert.equal(rows.at(-1).restoreBlocked,true)
  }
})
test('Aliyun cursor loops fail, missing share token errors',async()=>{
  const a=mock([{share_token:'abc'},{items:[],next_marker:'x'},{items:[],next_marker:'x'}])
  await assert.rejects(new a.ShareSession(parseLinks('https://www.alipan.com/s/abc')[0]).list(''),/分页/)
  const b=mock([{}])
  await assert.rejects(new b.ShareSession(parseLinks('https://pan.quark.cn/s/a')[0]).list(''),/提取码/)
})
test('imports only share URLs from classified v2 backups, rejects a bad checksum and never stores secrets',async()=>{
  const data = {package:'com.asterlink.app',schema:1,categories:{favorites:{cloudFavorites:[
    {session:{sourceLink:{normalizedUrl:'https://pan.quark.cn/s/abcd',passcode:'pass-secret'}}}
  ]},accounts:[{cookie:'synthetic-secret'}]}}
  const sha256=createHash('sha256').update(JSON.stringify(data)).digest('hex')
  let body = JSON.stringify({data,sha256,format:'asterlink-backup-v2'})
  const db=new Map()
  const {Library}=load({},{
    OpenMode:{READ_ONLY:0},openSync:()=>({fd:1}),closeSync(){},stat:async()=>({size:Buffer.byteLength(body)}),
    read:async(_,a)=>Buffer.from(body).copy(Buffer.from(a))
  },{DocumentViewPicker:class {async select(){return ['sample']}},DocumentSelectOptions:class {}},
  {getPreferencesSync:()=>({getSync:(k,v)=>db.get(k)??v,hasSync:k=>db.has(k),putSync:(k,v)=>db.set(k,v),deleteSync:k=>db.delete(k),flushSync(){},flush(){}})},
  {createHash:a=>{const h=createHash(a);return{update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}},
  {TextEncoder:class {encodeInto(s){return new TextEncoder().encode(s)}},TextDecoder:{create:()=>({decodeToString:b=>new TextDecoder().decode(b)})}})
  const library=new Library({})
  assert.equal(await library.restore(),1)
  assert.equal(await library.restore(),0)
  assert.equal(db.get('favorites').includes('secret'),false)
  body=body.replace('abcd','abcx')
  await assert.rejects(library.restore(),/校验/)
})

test('natural name order retains folder priority and compares long digit runs without rounding', () => {
  const rows = ['第10集','第2集','第1000000000000000001集','第1000000000000000000集','资料'].map(
    name => ({name,folder:name === '资料'}))
  assert.deepEqual(filterFiles(rows,'','名称',false).map(v=>v.name),
    ['资料','第2集','第10集','第1000000000000000000集','第1000000000000000001集'])
  assert.deepEqual(filterFiles(rows,'集','名称',true).slice(-2).map(v=>v.name),['第10集','第2集'])
})
test('guest file resolution validates the selected item, separates scan and browse state and sends no login', async()=>{
  for (const domain of ['quark.cn','uc.cn']) {
    const row={fid:'f',file_name:'报告.pdf',size:21,share_fid_token:'ft'}
    const entry={fid:'f',size:21,download_url:'https://cdn.'+domain+'/a'}
    const {ShareSession,calls}=mock([{data:{stoken:'st'}},{data:{list:[row]}},{data:{list:[]}},
      {data:[entry]}, {data:[{...entry,fid:'wrong'}]}, {data:[{...entry,size:22}]},
      {data:[{...entry,download_url:'https://cdn.'+domain+'.example.org/a'}]}, {code:403}])
    const session=new ShareSession(parseLinks('https://pan.'+domain+'/s/sample')[0])
    const [file]=await session.list('original')
    const scan=session.fork()
    await scan.list('other')
    assert.equal(session.parent,'original')
    const result=await scan.direct(file)
    assert.equal(result.url,entry.download_url)
    assert.equal(result.headers.Cookie,undefined)
    assert.equal(result.headers.Origin,undefined)
    assert.equal(JSON.parse(calls.at(-1).options.extraData).fids_token[0],'ft')
    for(let i=0;i<4;i++)await assert.rejects(session.direct(file))
    assert.ok(calls.every(c=>!c.options.header.Cookie))
    scan.cancel()
    await assert.rejects(scan.direct(file))
  }
})

test('guest download uses only provider-issued anonymous cookies and stops on the wrong host',async()=>{
  const row={fid:'7',share_fid_token:'grant',file_name:'a.txt',size:9}
  const {ShareSession,calls}=mock([{data:{stoken:'token'},cookies:[{name:'__pus',value:'guest'},
    {name:'other',value:'ignore'},{name:'__puus',value:'bad;value'}]},{data:{list:[row]}},
    {data:[{fid:'7',size:9,download_url:'https://cdn.quark.cn/file'}],cookies:[{name:'__pus',value:'fresh'}]}])
  const s=new ShareSession(parseLinks('https://pan.quark.cn/s/sample')[0])
  const [file]=await s.list('')
  const result=await s.fork().direct(file)
  assert.equal(calls[0].options.header.Cookie,undefined)
  assert.equal(calls[1].options.header.Cookie,'__pus=guest')
  assert.equal(calls[2].options.header.Cookie,'__pus=guest')
  assert.equal(result.headers.Cookie,'__pus=fresh')
  await assert.rejects(s.shareRequest('https://drive-pc.quark.cn.example.org/',{},''),/地址/)
  assert.equal(calls.length,3)
})

test('explicit account retry refreshes the exact share grant without saving to a drive', async () => {
  for (const [host,cdn] of [['pan.quark.cn','cdn.quark.cn'],['drive.uc.cn','cdn.uc.cn']]) {
    let account = '__pus=example; __puus=sample; unrelated=omit'
    const original = {id:'file', folder:false, bytes:88, name:'report.pdf', grant:'old'}
    const row = {fid:'file', file_name:'report.pdf', size:88, dir:0, share_fid_token:'new'}
    const {ShareSession,calls} = mock([{data:{stoken:'grant'}},{data:{list:[row]}},
      {data:[{fid:'file', size:88, download_url:'https://'+cdn+'/report'}]},
      {data:[{fid:'file', size:88, download_url:'https://'+cdn+':8081/report'}]}],
      {WebCookieManager:{fetchCookie:async () => account}})
    const s = new ShareSession(parseLinks('https://'+host+'/s/id')[0])
    const [file] = await s.prepareDownload('parent', [original], false)
    assert.ok(calls[1].url.includes('pdir_fid=parent'))
    const item = await s.direct(file)
    assert.equal(item.headers.Cookie, '__pus=example; __puus=sample')
    assert.deepEqual(JSON.parse(calls[2].options.extraData).fids_token,['new'])
    await assert.rejects(s.direct(file),/不匹配/)
    account = '__pus=changed; __puus=another'
    await assert.rejects(s.direct(file),/登录状态已变更/)
    assert.equal(calls.length,4)
    assert.ok(calls.every(c => !c.url.includes('save') && c.options.header.Cookie===item.headers.Cookie))
  }
})

test('account retry refuses incomplete login and changed or missing share files', async () => {
  const original = {id:'1',folder:false,bytes:12,name:'report.pdf',grant:'discard'}
  const link = parseLinks('https://pan.quark.cn/s/id')[0]
  const loggedOut = mock([],{WebCookieManager:{fetchCookie:async () => '__pus=alone'}})
  await assert.rejects(new loggedOut.ShareSession(link).prepareDownload('',[original],true),/登录/)
  assert.equal(loggedOut.calls.length,0)
  for (const list of [[],[{fid:'1',file_name:'report.pdf',size:99}],[{fid:'1',file_name:'other',size:12}]]) {
    const {ShareSession,calls} = mock([{data:{stoken:'ticket'}},{data:{list}}],
      {WebCookieManager:{fetchCookie:async () => '__pus=example; __puus=sample'}})
    await assert.rejects(new ShareSession(link).prepareDownload('',[original],true),/分享内容已变化/)
    assert.equal(calls.length,2)
  }
})

test('one tap uses a guest grant only when signed out and continues once after a real login',async()=>{
  const row={fid:'7',file_name:'sample.bin',size:27,share_fid_token:'guest-file'}
  let session=''
  const {ShareSession,calls}=mock([
    {data:{stoken:'guest-share'}},{data:{list:[row]}},{responseCode:401},
    {data:{stoken:'member-share'}},{data:{list:[{...row,share_fid_token:'member-file'}]}},
    {data:[{fid:'7',size:27,download_url:'https://cdn.quark.cn/download'}]}
  ],{WebCookieManager:{fetchCookie:async()=>session}})
  const browser=new ShareSession(parseLinks('https://pan.quark.cn/s/id')[0])
  const selected=await browser.list('dir')
  const anonymous=browser.fork()
  const files=await anonymous.prepareDownload('dir',selected,false)
  await assert.rejects(anonymous.direct(files[0]),/游客/)
  assert.equal(anonymous.loginRequired,true)
  assert.ok(calls.every(c=>!c.options.header.Cookie))
  session='__pus=one; __puus=two'
  const member=browser.fork()
  const updated=await member.prepareDownload('dir',selected,true)
  assert.equal(updated[0].grant,'member-file')
  assert.equal((await member.direct(updated[0])).url,'https://cdn.quark.cn/download')
  assert.equal(member.loginRequired,false)
  assert.equal(calls.length,6)
  assert.equal(calls.filter(c=>c.url.includes('save')).length,0)
  assert.ok(calls.slice(3).every(c=>c.options.header.Cookie===session))
  assert.equal(browser.grant(),'guest-share')
})

test('server errors and current-account permission failures do not loop back into login',async()=>{
  for(const status of [403,429,500]){
    const row={fid:'1',file_name:'test',size:9,share_fid_token:'file'}
    const {ShareSession}=mock([{data:{stoken:'ticket'}},{data:{list:[row]}},{responseCode:status}],
      {WebCookieManager:{fetchCookie:async()=> '__pus=one; __puus=two'}})
    const s=new ShareSession(parseLinks('https://drive.uc.cn/s/id')[0])
    const [file]=await s.prepareDownload('',[{id:'1',name:'test',folder:false,bytes:9}],false)
    await assert.rejects(s.direct(file))
    assert.equal(s.loginRequired,false)
  }
})
test('时间排序兼容秒、毫秒和 ISO 字符串，未知日期放最后', () => {
  const {fileTime} = load()
  assert.equal(fileTime(1700000000),1700000000000)
  assert.equal(fileTime('1700000000000'),1700000000000)
  assert.equal(fileTime('2023-11-14T22:13:20Z'),1700000000000)
  for (const value of ['', 0, '昨天', '123', Infinity, '0000']) assert.equal(fileTime(value),undefined)
  const files = [{name:'3.pdf',modified:3},{name:'1.txt',modified:1},{name:'2.PDF'}]
  assert.deepEqual(filterFiles(files,'','时间',true).map(f=>f.name),['3.pdf','1.txt','2.PDF'])
  assert.deepEqual(filterFiles(files,'','时间',false).map(f=>f.name),['1.txt','3.pdf','2.PDF'])
  assert.deepEqual(filterFiles(files,'','类型',false).map(f=>f.name),['2.PDF','3.pdf','1.txt'])
  assert.equal(files[0].name,'3.pdf')
})

test('移动目录与来源独立，拒绝自身、后代、原地和冲突名称',async()=>{
  const {destinationIssue}=await import('../entry/src/main/ets/cloud/Files.ts')
  const source={folder:true,id:'from',name:'source'}
  const item={folder:true,id:'docs',name:'docs'}
  const next={folder:true,id:'sub',name:'lesson'}
  assert.match(destinationIssue([item],'from',[source],[item]),/当前/)
  assert.match(destinationIssue([item],'from',[item],[]),/自身/)
  assert.match(destinationIssue([item],'from',[item,next],[]),/自身/)
  assert.match(destinationIssue([item],'from',[next],[{...item,id:'other'}]),/同名/)
  assert.equal(destinationIssue([item],'from',[next],[]),'')
  assert.equal(destinationIssue([item],'',[item],[]),'')
  assert.equal(destinationIssue([item],'from',[],[]),'')
})

test('favorites keep explicit extraction codes in protected storage only; copying a URL to history never copies a code',async()=>{
  const secrets=new Map(), records=new Map()
  const {libraryLink,Library}=load(null,null,null,{getPreferencesSync:()=>({
    getSync:(key,fallback)=>records.get(key)??fallback, hasSync:key=>records.has(key), putSync:(key,value)=>records.set(key,value),
    deleteSync:key=>records.delete(key),flushSync(){},flush(){}
  })},{createHash:algorithm=>{const h=createHash(algorithm);return{
    update:v=>h.update(Buffer.from(v)),digest:()=>h.digest('hex')}}},
    {TextEncoder:class{encodeInto(v){return new TextEncoder().encode(v)}}},null,null,
    {async put(k,v){secrets.set(k,v)},async read(k){return secrets.get(k)||''},async remove(k){secrets.delete(k)}})
  const url='https://pan.baidu.com/s/1example'
  const saved=libraryLink(parseLinks(url+'?pwd=q3xy')[0])
  assert.equal(saved.url,url)
  assert.equal(saved.code,'q3xy')
  assert.equal(libraryLink(parseLinks(url+'?sig=authentication&pwd=q3xy')[0]),undefined)
  assert.equal(libraryLink(parseLinks('https://example.org/private?pwd=q3xy')[0]),undefined)
  const lib=new Library({})
  await lib.favorite(saved,false)
  lib.persist('history',[saved])
  for(const data of records.values()) assert.doesNotMatch(data,/q3xy|pwd=/)
  assert.equal(lib.read('history')[0].code,'')
  assert.equal((await lib.favoriteCodes(lib.read('favorites')))[0].code,'q3xy')
  assert.equal(secrets.size,1)
  await lib.favorite(saved,true)
  assert.equal(secrets.size,0)
  for(const [address,path] of [
    ['https://yun.139.com/shareweb/#/w/i/share 提取码：Ax12','https://yun.139.com/shareweb/#/w/i/share'],
    ['https://yun.139.com/shareweb/#/w/i/Share_01?pwd=Ax12','https://yun.139.com/shareweb/#/w/i/Share_01'],
    ['https://www.feijipan.com/#/s/Share123?code=Ax12','https://www.feijipan.com/#/s/Share123']]) {
    const entry=libraryLink(parseLinks(address)[0])
    await lib.favorite(entry,false)
    lib.persist('history',[entry])
    for(const data of records.values()) assert.doesNotMatch(data,/Ax12|[?&]code=/)
    const [recent]=lib.read('history')
    assert.equal(recent.url,path)
    assert.equal(recent.code,'')
    const [favorite]=await lib.favoriteCodes(lib.read('favorites'))
    assert.equal(favorite.url,path)
    assert.equal(favorite.code,'Ax12')
    await lib.favorite(favorite,true)
    assert.equal(secrets.size,0)
  }
})

test('Quark and UC reject account and grant errors inside otherwise successful HTTP replies',async()=>{
  for(const host of ['pan.quark.cn','drive.uc.cn']){
    const link=parseLinks('https://'+host+'/s/fixture')[0]
    const row={fid:'1',file_name:'file.bin',size:91,share_fid_token:'fresh'}
    const data={list:[row]}
    for (const code of [23018,31001,401,'31001']) {
      for(const at of ['token','list','download']){
        const replies=[{data:{stoken:'test'}},{data},{data:[{fid:'1',size:91,download_url:'https://cdn.quark.cn/unsafe'}]}]
        Object.assign(replies[['token','list','download'].indexOf(at)],{status:200,code})
        const {ShareSession,calls}=mock(replies)
        const session=new ShareSession(link)
        await assert.rejects((async()=>{
          const [file]=await session.list('')
          await session.direct(file)
        })(),/登录/)
        assert.equal(session.loginRequired,true,host+' '+at+' '+code)
        assert.equal(calls.length,['token','list','download'].indexOf(at)+1)
      }
    }
    for (const code of [null,'',false,500,'1',{},[]]) {
      const {ShareSession}=mock([{data:{stoken:'test'}},{status:200,code,data}])
      const session=new ShareSession(link)
      await assert.rejects(session.list(''))
      assert.equal(session.loginRequired,false)
    }
  }
})

test('a stale Quark file grant is refreshed at most once in its original parent without saving or changing files', async()=>{
  for(const mode of ['ok','changed','stale']) {
    const link=parseLinks('https://pan.quark.cn/s/fixture')[0]
    const row={fid:'7',file_name:'file.bin',size:91,share_fid_token:'old'}
    const fresh={...row,share_fid_token:'fresh',size:mode==='changed'?105:91}
    const {ShareSession,calls}=mock([
      {data:{stoken:'old-folder'}},{data:{list:[row]}},{data:{list:[]}},
      {status:200,code:41020},{code:'0',data:{stoken:'new-folder'}},{status:'200',code:'0',data:{list:[fresh]}},
      mode==='stale'?{status:200,code:14001}:{code:'0',data:[{fid:'7',size:91,download_url:'https://cdn.quark.cn/result'}]}
    ])
    const session=new ShareSession(link)
    const [file]=await session.list('original')
    const scan=session.fork()
    await scan.list('different')
    if(mode==='ok') assert.equal((await scan.direct(file)).url,'https://cdn.quark.cn/result')
    else await assert.rejects(scan.direct(file),mode==='changed'?/已变化/:/凭据/)
    assert.equal(scan.loginRequired,false)
    assert.equal(calls.length,mode==='changed'?6:7)
    assert.ok(calls[5].url.includes('pdir_fid=original'))
    assert.equal(session.grant(),'old-folder')
    assert.ok(calls.every(c=>!c.url.includes('save')))
    if(mode!=='changed') assert.equal(JSON.parse(calls[6].options.extraData).fids_token[0],'fresh')
  }
})

test('retrying a protected share replaces only the code, never a host, signed query or unrelated favorite',()=>{
  const {correctShareCode}=load()
  const bad=parseLinks('https://pan.baidu.com/s/test?pwd=Erro')[0]
  const fresh=correctShareCode(bad,' Ab12 ')
  assert.equal(fresh.url,'https://pan.baidu.com/s/test')
  assert.equal(fresh.code,'Ab12')
  assert.equal(bad.code,'Erro')
  const plane=parseLinks('https://www.feijipan.com/#/s/Report?code=A1b2')[0]
  assert.equal(correctShareCode(plane,'Q123')?.url,'https://www.feijipan.com/#/s/Report')
  for(const code of ['','\u202e','abc\nxyz','token=secret','strange%20value']){
    assert.equal(correctShareCode(bad,code),undefined)
  }
  for(const url of ['https://cdn.example/file?sig=one','https://pan.baidu.com/s/a?secret=abc']){
    assert.equal(correctShareCode(parseLinks(url)[0],'B3tg'),undefined)
  }
})

test('Quark and UC saves use the refreshed folder token, never the earlier guest grant or a download endpoint',async()=>{
  const account={WebCookieManager:{fetchCookie:async()=>'__pus=a; __puus=b'}}
  for(const host of ['pan.quark.cn','drive.uc.cn']){
    const parent={id:'folder',name:'photos',folder:true,bytes:0}
    const source={id:'file',name:'demo',folder:false,bytes:5,grant:'old'}
    const data=[{data:{stoken:'new',first_fid:'home'}},
      {data:{list:[{fid:parent.id,file_name:parent.name,dir:1}]}},
      {data:{list:[{fid:source.id,file_name:source.name,dir:0,size:5,share_fid_token:'fresh'}]}}]
    const {calls,ShareSession}=mock(data,account)
    const s=new ShareSession(parseLinks('https://'+host+'/s/Ab3')[0])
    const request=await s.prepareRestore([source],[parent],()=>true)
    assert.equal(request.items[0].grant,'fresh')
    assert.equal(request.token,'new')
    assert.equal(request.parent,'folder')
    assert.equal(source.grant,'old')
    assert.equal(calls.length,3)
    assert.ok(!calls.some(c=>/download|save/.test(c.url)))
  }
})

test('Ali saves honor transfer permissions separately from download availability',async()=>{
  for(const denied of [false,true]){
    const s=mock([{share_token:'current'},{items:[{file_id:'id',name:'a',type:'file',size:5,can_download:false,can_save:!denied}]}])
    const session=new s.ShareSession(parseLinks('https://www.alipan.com/s/Ab3')[0])
    const task=session.prepareRestore([{id:'id',name:'a',bytes:5,folder:false}],[],()=>true)
    if(denied) await assert.rejects(task,/不允许转存/)
    else {
      const result=await task
      assert.equal(result.shareId,'Ab3')
      assert.equal(result.token,'current')
    }
  }
})

test('only explicit cross-drive copies may merge an unambiguous writable namesake folder',async()=>{
  const {destinationIssue}=await import('../entry/src/main/ets/cloud/Files.ts')
  const item={folder:true,id:'my-folder',name:'docs'}
  const existing={folder:true,id:'their-folder',name:'docs'}
  const problem=(rows,selection=[item])=>destinationIssue(selection,'',[],rows,false,true)
  assert.equal(problem([existing]),'')
  for(const conflict of [{...existing,readOnly:true},{...existing,folder:false},{...existing,name:'DOCS'},
      {...existing,id:''}])assert.ok(problem([conflict]))
  assert.ok(problem([existing,{...existing,id:'other'}]))
  assert.ok(problem([existing],[{...item,folder:false}]))
  assert.ok(problem([],[item,{...item,id:'second',name:'DOCS'}]))
  assert.ok(destinationIssue([item],'',[],[existing]))
})

test('Quark and UC use exact ticket lengths when the directory omits size and reject incomplete pages', async () => {
  for (const host of ['quark.cn','uc.cn']) {
    const link=parseLinks('https://pan.'+host+'/s/item')[0]
    const row={fid:'1',file_name:'sample.bin',share_fid_token:'item'}
    const ticket={fid:'1',size:'330543057',download_url:'https://cdn.'+host+'/file'}
    const open=(list,...replies)=>{
      const {ShareSession}=mock([{data:{stoken:'grant'}},{data:{list}},...replies.map(t=>({data:[t]}))])
      return new ShareSession(link)
    }
    for (const entry of [row,{...row,size:'330543057'},{...row,fsize:'330543057'}]) {
      const session=open([entry],ticket)
      const [file]=await session.list('')
      assert.equal(file.bytes,entry===row?0:330543057)
      assert.equal((await session.direct(file)).bytes,330543057)
      assert.equal(file.bytes,entry===row?0:330543057)
    }
    for (const size of [undefined,-1,'1e3',' 20 ',false,1.5,Number.MAX_SAFE_INTEGER+1]) {
      const session=open([row],{...ticket,size})
      await assert.rejects(session.direct((await session.list(''))[0]),/不匹配/)
    }
    const empty=open([{...row,size:'0'}],ticket)
    await assert.rejects(empty.direct((await empty.list(''))[0]),/不匹配/)
    const session=open([{...row,dir:'1'},{...row,fid:'2',isdir:'1'}])
    assert.ok((await session.list('')).every(entry=>entry.folder))
    for(const list of [[row,{}],[row,row],[row,{...row,dir:true}],[{...row,size:21,fsize:22}]]) {
      await assert.rejects(open(list).list(''),/刷新/)
    }
  }
})

test('single-link clipboard text round-trips extraction codes without stealing a URL scheme',()=>{
  for (const address of ['https://wwanc.lanzouq.com/bShare123','https://example.ctfile.com/f/1123-456']) {
    for(const code of ['aB','http','HtTPs','A0a1b2c3d4e5']) {
      const links=parseLinks(address+' 提取码：'+code)
      assert.equal(links.length,1)
      assert.equal(links[0].url,address)
      assert.equal(links[0].code,code)
    }
    for(const text of ['提取码：https://pan.quark.cn/s/abc','提取码：http://other.invalid/file','口令 https://drive.uc.cn/s/file']){
      const links=parseLinks(address+' '+text)
      assert.equal(links.length,2)
      assert.ok(links.every(link=>!link.code))
    }
  }
})

test('Quark and UC refresh missing grants and empty tickets once on the same guest or signed-in file',async()=>{
  for (const [host,cdn] of [['pan.quark.cn','cdn.quark.cn'],['drive.uc.cn','cdn.uc.cn']]) {
    for(const member of [false,true]) for(const missing of [false,true]) {
      const file={fid:'7',file_name:'archive.zip',size:30,updated_at:1700000000,share_fid_token:missing?undefined:'first'}
      const first=[{data:{stoken:'first-share'}},{data:{list:[file]}}]
      const credential='__pus=account; __puus=session'
      const {ShareSession,calls}=mock([...first,...(member?first:[]),...(missing?[]:[{status:200,code:0,data:[]}]),
        {data:{stoken:'renewed'}},{data:{list:[{...file,share_fid_token:'second'}]}},
        {data:[{fid:'7',size:30,download_url:'https://'+cdn+'/file'}]}],
        {WebCookieManager:{fetchCookie:async()=>member?credential:''}})
      const browser=new ShareSession(parseLinks('https://'+host+'/s/token')[0])
      const listed=await browser.list('parent')
      const job=browser.fork()
      const [selected]=await job.prepareDownload('parent',listed,member)
      const ticket=await job.direct(selected)
      assert.equal(ticket.url,'https://'+cdn+'/file')
      assert.equal(ticket.headers.Cookie,member?credential:undefined)
      assert.equal(job.loginRequired,false)
      assert.equal(calls.length,(member?4:2)+(missing?0:1)+3)
      assert.equal(new URL(calls.at(-2).url).searchParams.get('pdir_fid'),'parent')
      const data=JSON.parse(calls.at(-1).options.extraData)
      assert.equal(data.stoken,'renewed')
      assert.deepEqual(data.fids_token,['second'])
      assert.equal(calls.some(c=>c.url.includes('/save')),false)
      assert.equal(browser.grant(),'first-share')
    }
  }
})

test('shared ticket recovery rejects denied, unregistered, ambiguous, version-changed and still empty files',async()=>{
  const row={fid:'7',file_name:'archive.zip',size:30,mtime:1700000000,md5:'1'.repeat(32),share_fid_token:'first'}
  const ticket={fid:'7',size:30,download_url:'https://cdn.uc.cn/file'}
  const start=[{data:{stoken:'first-share'}},{data:{list:[row]}}]
  const open=async replies=>{
    const {ShareSession,calls}=mock(replies)
    const job=new ShareSession(parseLinks('https://drive.uc.cn/s/t')[0])
    const [picked]=await job.list('dir')
    return {job,calls,picked}
  }
  for (const reply of [{code:429,data:[]},{status:403,data:[]},{can_download:false,data:[]},
    {data:[{...ticket,disable_download:true}]},{data:[{...ticket,md5:'2'.repeat(32)}]},
    {data:[ticket,ticket]},{data:[{...ticket,fid:'5'}]}]) {
    const {job,calls,picked}=await open([...start,reply])
    await assert.rejects(job.direct(picked))
    assert.equal(calls.length,3)
  }
  for (const change of [{mtime:1700000001},{md5:'2'.repeat(32)},{can_download:0},{share_fid_token:undefined},{}]){
    const {job,calls,picked}=await open([...start,{data:[]},start[0],{data:{list:[{...row,...change}]}},{data:[]}])
    await assert.rejects(job.direct(picked))
    assert.equal(calls.length,Object.keys(change).length?5:6)
  }
  for (const replies of [[{...start[0],can_download:false},start[1]],
    [start[0],{data:{list:[row],disableDownload:1}}],[start[0],{data:{list:[{...row,downloadable:false}]}}]]) {
    const {job,calls,picked}=await open(replies)
    assert.equal(picked.downloadBlocked,true)
    await assert.rejects(job.direct({...picked,downloadBlocked:false}),/不允许/)
    await assert.rejects(job.direct({...picked,id:'unknown',grant:''}),/凭据/)
    assert.equal(calls.length,2)
  }
})

test('Wopan full and short public links retain routing fields and keep share codes out of history',()=>{
  const {libraryLink,displayUrl}=load()
  for(const [original,expected] of [
    ['https://pan.wo.cn/?shareId=A_1&shareCode=A123','https://pan.wo.cn/?shareId=A_1'],
    ['https://pan.wo.cn/#/share_code?surl=A_1&shareCode=A123','https://pan.wo.cn/#/share_code?surl=A_1'],
    ['https://panservice.mail.wo.cn/h5/wocloudshare/?clientId=1001000035&shareCode=A123&shareId=A_1',
     'https://panservice.mail.wo.cn/h5/wocloudshare/?clientId=1001000035&shareId=A_1'],
    ['https://pan.wo.cn/s/A_1?shareCode=A123','https://pan.wo.cn/s/A_1'],
    ['https://pan.wo.cn/s/A_1?from=copy 提取码：A123','https://pan.wo.cn/s/A_1?from=copy']
  ]){
    const [link]=parseLinks(original)
    const item=libraryLink(link)
    assert.equal(item?.url,expected,original)
    assert.equal(item.code,'A123')
    assert.equal(publicHistory(item),true)
    assert.ok(!displayUrl(link.url).includes('A123'))
    if(link.url.includes('shareCode='))assert.equal(libraryLink({...link,code:'xxxx'}),undefined)
  }
  for(const raw of ['?shareId=A&token=private','?shareId=A&surl=B','?shareId=A&clientId=other',
    '?shareId=A&shareCode=a&shareCode=b','#/share_code?shareId=A&extra=X','s/id?shareId=B','s/id?from=sensitive',
    '?shareId=A%23token','?surl=A?shareCode=A123','?shareId=abc&shareCode=abc%26cookie']){
    const [link]=parseLinks('https://pan.wo.cn/'+raw)
    assert.equal(libraryLink(link),undefined,raw)
  }
})

test('native query-based shares keep their public ID after code edits and history lookup',()=>{
  const {libraryLink,displayUrl,correctShareCode}=load()
  for(const [url,plain,platform] of [
    ['https://pan.baidu.com/share/init?surl=Ab_C-d&pass=b123','https://pan.baidu.com/share/init?surl=Ab_C-d','baidu'],
    ['https://pan.baidu.com/share/link?pwd=b123&surl=Id_1','https://pan.baidu.com/share/link?surl=Id_1','baidu'],
    ['https://www.123pan.com/?sk=Ab_C-d&accessCode=b123','https://www.123pan.com/?sk=Ab_C-d','pan123'],
    ['https://www.123684.com/s?pwd=b123&sk=ID-A','https://www.123684.com/s?sk=ID-A','pan123'],
    ['https://yun.139.com/share?linkID=Ab_cd&pwd=b123','https://yun.139.com/share?linkID=Ab_cd','c139'],
    ['https://caiyun.139.com/shareweb/?accessCode=b123&linkID=Ab_cd','https://caiyun.139.com/shareweb/?linkID=Ab_cd','c139'],
    ['https://url69.ctfile.com/dir/1-2?d=1700&p=b123','https://url69.ctfile.com/dir/1-2?d=1700','ctfile']
  ]){
    const [link]=parseLinks(url+' 提取码：other')
    assert.equal(link.platform,platform)
    assert.equal(link.code,'b123',url)
    assert.equal(publicHistory(link),false)
    assert.equal(displayUrl(url),plain.slice(8))
    const item=libraryLink(link)
    assert.equal(item?.url,plain,url)
    assert.equal(publicHistory(item),true)
    assert.equal(libraryLink({...link,code:'bad1'}),undefined)
    const changed=correctShareCode(link,'ok12')
    assert.equal(changed.url,plain)
    assert.equal(changed.code,'ok12')
    assert.equal(parseLinks(plain+'（访问密码：xy19）')[0].code,'xy19')
    assert.equal(parseLinks(plain+'（访问密码：xy19）')[0].url,plain)
  }
})

test('provider-specific share codes use the same safe route on paste, edit and reopen',()=>{
  const {libraryLink,displayUrl}=load()
  for(const [plain,suffix] of [
    ['https://pan.xunlei.com/s/Foo-1','?pass_code=b123'],
    ['https://xunlei.com/s/Foo-1','#pass_code=b123'],
    ['https://www.mypikpak.net/s/ABC_2','?pass_code=b123'],
    ['https://author.share.123pan.cn/123pan/Ab-3','?accessCode=b123'],
    ['https://share.feijipan.com/s/ID0001','?code=b123'],
    ['https://www.ilanzou.com/s/ID0001','#b123'],
    ['https://url53.ctfile.com/f/5-8-ID','?P=b123'],
    ['https://url.ctfile.cn/#/file/5-8-ID','?p=b123'],
    ['https://www.400gb.com/d/key-123','#b123'],
    ['https://pipipan.com/s/ID456','#p=b123'],
    ['https://www.545c.com/dir/ID456','?code=b123'],
    ['https://url69.ctfile.com/d/ID456','?p=%62%31%32%33']
  ]){
    const raw=plain+suffix
    const [link]=parseLinks('提取码：no01\n'+raw)
    assert.equal(link.code,'b123',raw)
    assert.equal(link.url,raw)
    assert.equal(publicHistory(link),false)
    assert.equal(libraryLink(link)?.url,plain)
    assert.equal(displayUrl(raw),plain.slice(8))
    assert.equal(parseLinks(plain)[0].code,'')
    assert.equal(publicHistory(parseLinks(plain)[0]),true)
    const pasted=parseLinks('['+raw+']('+raw+')')
    assert.equal(pasted.length,1)
    assert.equal(pasted[0].url,raw)
    assert.equal(pasted[0].code,'b123')
  }
})

test('unknown, conflicting, encoded or authenticated parameters never become shared bookmark routes',()=>{
  const {libraryLink}=load()
  for(const url of [
    'https://pan.baidu.com/share/init?surl=A&surl=B',
    'https://pan.baidu.com/share/init?surl=A&token=secret',
    'https://pan.baidu.com/share/link?surl=A&pass=b123&pwd=b123',
    'https://pan.baidu.com/share/init?surl=A%26pwd%3Db123',
    'https://pan.baidu.com/share/init?surl=A#pwd=b123',
    'https://pan.baidu.com/login?surl=A',
    'https://pan.baidu.com/s/1ID?surl=Other',
    'https://pan.baidu.com.evil.test/share/init?surl=A',
    'https://pan.baidu.com:8080/share/init?surl=A',
    'http://pan.baidu.com/share/init?surl=A',
    'https://www.123pan.com/s/ABC?sk=other',
    'https://www.123684.com/s?sk=ID&sign=secret',
    'https://www.123684.com/login?sk=ID',
    'https://yun.139.com/share?linkID=abc&linkCode=secret',
    'https://yun.139.com/share?linkCode=secret',
    'https://yun.139.com/share?linkID=one&linkID=two',
    'https://url69.ctfile.com/d/abc?p=b123&fk=private',
    'https://url69.ctfile.com/d/abc?d=one',
    'https://url69.ctfile.com/d/abc?d=1&d=2',
    'https://url69.ctfile.com/d/abc?p=b123&accessCode=no01',
    'https://url69.ctfile.com/help/d/abc?p=b123',
    'https://url69.ctfile.com/d/abc?p=%2526',
    'https://url69.ctfile.com/d/abc?p=overlongCodeHere',
    'https://url69.ctfile.com/d/abc?p=http',
    'https://pan.xunlei.com/s/ABC?pass_code_token=secret',
    'https://pan.xunlei.com/s/ABC?pass_code=b123&sign=private',
    'https://www.mypikpak.com/s/ABC?pass_code=a',
    'https://share.feijipan.com/s/Abcd?code=a12345',
    'https://api.feijipan.com/s/Abcd?code=b123'
  ]){
    const [link]=parseLinks(url)
    assert.ok(link,url)
    assert.equal(publicHistory(link),false,url)
    assert.equal(libraryLink(link),undefined,url)
  }
})

test('standalone access codes require an actual share path and never turn an encoded parameter into history',()=>{
  const {libraryLink}=load()
  for(const raw of ['https://pan.baidu.com/share/init?password=abcd','https://pan.baidu.com/login?pwd=A123',
    'https://www.123pan.com/s?pwd=abc1','https://yun.139.com/share?pwd=abc1',
    'https://www.ctfile.com/f/123%3Fsign%3Dabc123',
    'https://pan.xunlei.com/s/123%253fpass_code%253Dabc1',
    'https://www.123pan.com/s/name%23authorization=example',
    'https://pan.baidu.com/s/1Key%3Faccess_token=example?pwd=abc1']){
    const [link]=parseLinks(raw)
    assert.ok(link,raw)
    assert.equal(publicHistory(link),false,raw)
    assert.equal(libraryLink(link),undefined,raw)
  }
  for(const raw of ['https://pan.baidu.com/s/1File_A','https://yun.139.com/w/i/Big1',
    'https://caiyun.139.com/w/File-B','https://share.weiyun.com/s/Example','https://www.guangyapan.com/s/Study_Ab']){
    const [link]=parseLinks(raw+'?accessCode=u123')
    assert.equal(link.code,'u123',raw)
    assert.equal(libraryLink(link)?.url,raw)
  }
  assert.ok(libraryLink(parseLinks('https://pan.quark.cn/s/album%23A')[0]))
})
