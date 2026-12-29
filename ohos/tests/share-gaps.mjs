// Offline provider requests for the paste examples in test/link_parser_test.dart.
// No webview, account or network is needed.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const source = ['core/Providers.ts','core/Links.ts','cloud/Files.ts','cloud/Capabilities.ts',
  'cloud/ContentLinks.ts','cloud/ShareSession.ets'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const create = new Function('rcp','canList',stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn { parseLinks, libraryLink, ShareSession }')

async function checkPaste(input) {
  const requests=[]
  const rcp={
    Request:class {
      constructor(url,method,headers,body) { Object.assign(this,{url:new URL(url),method,headers,body}) }
    },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      return {cancel(){},close(){},async fetch(req) {
        assert.ok(!req.headers.Cookie)
        const token=req.url.pathname.endsWith('/share/sharepage/token')
        if(token) {
          const {pwd_id,passcode}=JSON.parse(req.body)
          requests.push([req.url.hostname,pwd_id,passcode])
        }
        const data=token?{stoken:'synthetic'}:{list:[]}
        return {statusCode:200,toString:()=>JSON.stringify({data})}
      }}
    }
  }
  const {parseLinks,libraryLink,ShareSession}=create(rcp,()=>false)
  const links=parseLinks(input)
  for (const link of links) {
    const session=new ShareSession(link)
    try { await session.list('') } finally { session.cancel() }
  }
  return {requests,links,saved:links.map(libraryLink)}
}

const quark='https://pan.quark.cn/s/First'
const uc='https://drive.uc.cn/s/Second'
const requestPair=(left,right)=>[['drive-pc.quark.cn','First',left],['pc-api.uc.cn','Second',right]]

test('leading, trailing and same-line extraction codes stay with their own provider before deduplication',async()=>{
  for (const [input,a,b] of [
    ['提取码：aaaa\n'+quark+'\n密码：bbbb\n'+uc,'aaaa','bbbb'],
    [quark+'\r\n\r\n提取码：bbbb\r\n'+uc,'','bbbb'],
    [quark+' 提取码：aaaa\n访问码：bbbb '+uc,'aaaa','bbbb'],
    [quark+'\n提取码：aaaa\n\n'+uc+'\n密码：bbbb','aaaa','bbbb'],
    [quark+'?pwd=aaaa 提取码：xxxx\n口令是【bbbb】 '+uc,'aaaa','bbbb'],
    [quark+'\n\n提取码：aaaa '+quark+'\n\n访问码为：bbbb '+uc,'aaaa','bbbb']
  ]) {
    const {requests,saved}=await checkPaste(input)
    assert.deepEqual(requests,requestPair(a,b),input)
    assert.deepEqual(saved.map(l=>l.code),[a,b],input)
  }
  const {parseLinks}=create(null,()=>false)
  for(const text of ['账号密码：A123\n'+quark, '登录密码：A123\n'+quark,
    quark+' 解压密码：A123', quark+' user_pwd=abcd',quark+' 密码：abcdefghijklm',
    quark+'\n无效地址 https://user:pass@example.org/a 提取码：bbbb']) {
    assert.equal(parseLinks(text)[0].code,'',text)
  }
  for(const suffix of ['?pass_code=', '?accessCode=', '?accessCode=irrelevant']) {
    assert.equal(parseLinks(quark+suffix+' 提取码：R123')[0].code,'R123')
  }
  for(const url of ['https://mypikpak.com/s/id?pass_code=Real',
    'https://pan.wo.cn/s/abc?shareCode=Real','https://www.ctfile.com/d/1?p=Real']) {
    assert.notEqual(parseLinks('提取码：Fake\n'+url)[0].code,'Fake')
  }
})

test('an adjacent code label is removed from the public share URL and sent in the token request',async()=>{
  const {requests,links,saved}=await checkPaste('我分享了「旅行视频」：pan.quark.cn/s/Abc123提取码：a1B2，复制后打开。')
  assert.deepEqual(requests,[['drive-pc.quark.cn','Abc123','a1B2']])
  assert.equal(links[0].url,'https://pan.quark.cn/s/Abc123')
  assert.equal(saved[0].code,'a1B2')
  const {parseLinks}=create(null,()=>false)
  for(const url of ['https://share.weiyun.com/s/Abcd','https://www.feijipan.com/s/Abcd',
    'https://yun.139.com/shareweb/#/w/i/Abcd','https://cloud.189.cn/t/Abcd']) {
    const [item]=parseLinks(url+'（访问码为【a1B2】）')
    assert.deepEqual([item.url,item.code],[url,'a1B2'])
  }
  for(const original of ['https://cdn.example.org/密码1234?sig=abc%2FZ',
    'https://www.lanzouj.com/密码1234','https://pan.quark.cn/s/Abc?sig=提取码1234',
    'https://pan.quark.cn/s/File密码1234?sig=abc%2FZ','https://pan.quark.cn/s/File密码1234/part']) {
    const [item]=parseLinks(original)
    assert.equal(item.url,original)
    assert.equal(item.code,'')
  }
})
