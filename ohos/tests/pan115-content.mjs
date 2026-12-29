// Provider protocol fixtures only. Requests never leave this process.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { constants, createPublicKey, publicEncrypt } from 'node:crypto'

const source = ['ContentLinks.ts','Pan115Content.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/cloud/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('util','cryptoFramework','rcp',stripTypeScriptTypes(source,{mode:'transform'}) +
  '\nreturn {Pan115Content,Pan115Codec}')
const api = {
  Base64Helper: class {
    decodeSync(value) { return new Uint8Array(Buffer.from(value,'base64')) }
    encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64') }
  },
  TextEncoder: class { encodeInto(value) {return new TextEncoder().encode(value)} }
}

test('Pan115 interoperates with the upstream independent Go request vector using the bundled public key',async()=>{
  const {Pan115Codec}=build(api,{
    CryptoMode:{ENCRYPT_MODE:1},
    createRandom:()=>({generateRandomSync:n=>({data:Uint8Array.from({length:n},(_,i)=>i)})}),
    createAsyKeyGenerator:algo=>{
      assert.equal(algo,'RSA1024')
      return {convertKey:async(pub,priv)=>{
        assert.equal(priv,null)
        return {pubKey:createPublicKey({key:pub.data,format:'der',type:'spki'})}
      }}
    },
    createCipher(kind){
      let key
      return {
        async init(mode,pub) { assert.equal(mode,1);key=pub },
        async doFinal({data}) {
          // Fixed padding only in the upstream test vector. The device uses the system PKCS1 mode.
          const block=kind==='RSA1024|PKCS1'?
            Buffer.concat([Buffer.of(0,2),Buffer.alloc(125-data.length,1),Buffer.of(0),data]):data
          return {data:new Uint8Array(publicEncrypt({key,padding:constants.RSA_NO_PADDING},block))}
        }
      }
    }
  })
  const codec=new Pan115Codec()
  assert.equal(await codec.encode({pickcode:'pick123'}),
    'Vcf/MlC0eTWJOdJLuTVhFT/bk8gzpW1DZZn2MQcFeORxVFuZHyoEG5MEPYLso5Q+y+fNQoeYdYv+BB+2jGLQsrW+rvxXHyrnjlXuBX+PWN/lZvJsoGMDBXmnJPwJj3H7ZjV7igSRd+sUdIujVQg+RawCVDeCuZ3t7z5opcj/bCY=')
  await assert.rejects(codec.read(''),/大小异常/)
  await assert.rejects(codec.read('AA=='),/不完整/)
  await assert.rejects(codec.read(Buffer.alloc(128).toString('base64')),/无效/)
})

test('115 scopes account grants to the API, recognizes both download shapes and checks the selected file',async()=>{
  const url='https://cdn.115.com/media'
  const recorded=[]
  const apiCookie='UID=example; CID=sample; SEID=demo'
  let endpoint=''
  const {Pan115Content,Pan115Codec}=build(api,{
    createRandom:()=>({generateRandomSync:n=>({data:new Uint8Array(n)})})
  },{
    createSession(config){
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        endpoint=req.url
        assert.equal(req.headers.Cookie,apiCookie)
        return {statusCode:200, cookies:[{name:'SEID',value:'omit'},{name:'acw_tc',value:'cdn-ticket'}],
          toString:()=>JSON.stringify({state:true,data:'sample'})}
      }}
    },
    Request:class {constructor(url,method,headers){Object.assign(this,{url,method,headers})}}
  })
  const file={id:'11',name:'demo',bytes:42,grant:'pick'}
  const entry={fid:'11',file_size:42,pick_code:'pick',url:{url}}
  let reply
  Pan115Codec.prototype.encode=async fields=>{recorded.push(fields);return 'example'}
  Pan115Codec.prototype.read=async()=>reply
  const client=new Pan115Content()
  reply={'11':entry}
  const personal=await client.direct(file,apiCookie)
  assert.equal(personal.url,url)
  assert.equal(personal.headers.Cookie,'acw_tc=cdn-ticket')
  assert.equal(new URL(endpoint).pathname,'/app/chrome/downurl')
  assert.deepEqual(recorded.pop(),{pickcode:'pick'})
  reply=entry
  const share=await client.direct(file,apiCookie,'s123','demo')
  assert.equal(share.headers.Cookie,'acw_tc=cdn-ticket')
  assert.equal(new URL(endpoint).pathname,'/app/share/downurl')
  assert.deepEqual(recorded.pop(),{share_code:'s123',receive_code:'demo',file_id:'11'})
  for(const bad of [{file_size:41},{fid:'18'},{url:{url:'https://cdn.115.com.bad.example/foreign'}}]){
    reply={...entry,...bad}
    await assert.rejects(client.direct(file,apiCookie,'s123'))
  }
  reply={'11':{...entry,pick_code:'other'}}
  await assert.rejects(client.direct(file,apiCookie),/不匹配/)
  client.cancel()
  await assert.rejects(client.direct(file,apiCookie))
})
