// Run the production parser and provider code with synthetic, offline responses.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { createHash } from 'node:crypto'
const source = 'function canList(id) {return false}\n' + ['core/Providers.ts', 'core/Links.ts', 'cloud/Files.ts', 'cloud/ShareSession.ets','core/Library.ets']
  .map(f => readFileSync(new URL('../entry/src/main/ets/'+f,import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const load = new Function('http','fs','picker','preferences','hash','util',
  stripTypeScriptTypes(source,{ mode: 'transform' }) + '\nreturn { parseLinks, publicHistory, providers, githubRoute, filterFiles, ShareSession, Library }')
const {parseLinks,publicHistory,providers,githubRoute,filterFiles} = load()
test('domain boundaries, aliases, mixed pasted shares and distinct passcodes', () => {
  assert.equal(providers.length,18)
  for(const p of providers) for(const host of p.hosts) {
    const [link] = parseLinks('https://'+host+'/s/abc')
    assert.equal(link.platform, host==='raw.githubusercontent.com'||host==='codeload.github.com'?'direct':p.id)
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
  assert.equal(parseLinks('https://github.com/example/repo/releases/download/v1/x.zip')[0].platform,'direct')
})
test('GitHub tree, release tags, local sort and directory priority',()=>{
  assert.equal(githubRoute('https://github.com/a/b/releases/tag/v1%2B2').root,'tags/v1%2B2')
  assert.equal(githubRoute('https://github.com/a/b/tree/main/a%20b/c').root,'a b/c')
  assert.throws(()=>githubRoute('https://git.example/a/b'))
  const rows = [{name:'a',bytes:1,folder:false},{name:'b',bytes:3,folder:false},{name:'c',bytes:0,folder:true}]
  assert.deepEqual(filterFiles(rows,'',true,true).map(i=>i.name),['c','b','a'])
  assert.equal(filterFiles(rows,'B',false,false)[0].name,'b')
  assert.equal(rows[0].name,'a')
})
function mock(values) {
  const calls = []
  const http = {RequestMethod:{POST:1,GET:0},HttpDataType:{STRING:0},createHttp(){
    return {destroy(){},request:async(url,options)=>{
      calls.push({url,options})
      if(!values.length) throw Error('Unexpected request')
      return {responseCode:200,result:JSON.stringify(values.shift())}
    }}
  }}
  return {...load(http),calls}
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
test('Aliyun cursor loops fail, missing share token errors, GitHub assets bind without credentials',async()=>{
  const a=mock([{share_token:'abc'},{items:[],next_marker:'x'},{items:[],next_marker:'x'}])
  await assert.rejects(new a.ShareSession(parseLinks('https://www.alipan.com/s/abc')[0]).list(''),/分页/)
  const b=mock([{}])
  await assert.rejects(new b.ShareSession(parseLinks('https://pan.quark.cn/s/a')[0]).list(''),/提取码/)
  const c=mock([{assets:[{name:'asset',size:345,browser_download_url:'https://github.com/a/b/releases/download/v1/file'}]}])
  const items=await new c.ShareSession(parseLinks('https://github.com/a/b/releases')[0]).list('')
  assert.equal(items[0].bytes,345)
  assert.equal(c.calls[0].url,'https://api.github.com/repos/a/b/releases/latest')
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
  {getPreferencesSync:()=>({getSync:(k,v)=>db.get(k)??v,putSync:(k,v)=>db.set(k,v),flush(){}})},
  {createHash:a=>{const h=createHash(a);return{update:b=>h.update(Buffer.from(b)),digest:()=>h.digest('hex')}}},
  {TextEncoder:class {encodeInto(s){return new TextEncoder().encode(s)}},TextDecoder:{create:()=>({decodeToString:b=>new TextDecoder().decode(b)})}})
  const library=new Library({})
  assert.equal(await library.restore(),1)
  assert.equal(await library.restore(),0)
  assert.equal(db.get('favorites').includes('secret'),false)
  body=body.replace('abcd','abcx')
  await assert.rejects(library.restore(),/校验/)
})
