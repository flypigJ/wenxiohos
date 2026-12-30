// The provider codec is an opaque boundary. Only synthetic, decoded receipts
// and synthetic response cookies are passed into the download adapter.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source=name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
const content=source('Pan115Content.ets')
const wire=[source('Files.ts'),source('ContentLinks.ts'),content.slice(content.indexOf('interface Pan115Spec'))]
  .join('\n').replace(/^import .+$/gm,'').replace(/^export /gm,'')
const build=new Function('rcp','Pan115Codec','desktop115',stripTypeScriptTypes(wire,{mode:'transform'})+
  '\nreturn Pan115Content')
const original={id:'42',name:'clip.mp4',bytes:700,grant:'pick',folder:false}
const target='https://dl.115cdn.com/file?c=1'
const row={file_size:'700',url:{url:target}}

function request(share,patch={},extra={},file=original) {
  const receipt=share?{...row,fid:'42',...patch}:{42:{...row,pick_code:'pick',...patch}}
  const rcp={
    Request:class{constructor(url,method,headers){Object.assign(this,{url:new URL(url),method,headers})}},
    createSession(config){
      assert.equal(config.requestConfiguration.transfer.autoRedirect,false)
      return {close(){},async fetch(req){
        assert.equal(req.method,'POST')
        assert.equal(req.url.origin,'https://proapi.115.com')
        assert.equal(req.url.pathname,share?'/app/share/downurl':'/app/chrome/downurl')
        assert.equal(req.headers.Cookie,'UID=fixture')
        return {statusCode:200,toString:()=>JSON.stringify({state:true,data:'opaque',...extra}),
          cookies:[{name:'UID',value:'no'},{name:'acw_tc',value:'ticket'},{name:'acw_tc2',value:'gone',maxAge:0}]}
      }}
    }
  }
  const Type=build(rcp,class{
    async encode(fields){
      assert.deepEqual(fields,share?{share_code:'share',receive_code:'ab12',file_id:'42'}:{pickcode:'pick'})
      return 'request'
    }
    async read(value){assert.equal(value,'opaque');return receipt}
  },'Mozilla/5.0')
  return new Type().direct(file,'UID=fixture',share?'share':'',share?'ab12':'')
}

for(const shared of [false,true])test('115 '+(shared?'share':'personal')+' links require an exact, unambiguous grant',async()=>{
  const ok=await request(shared)
  assert.equal(ok.url,target)
  assert.equal(ok.headers.Cookie,'acw_tc=ticket')
  for(const extra of [{errno:403},{success:false},{allowDownload:false}]) {
    await assert.rejects(request(shared,{},extra),/授权/)
  }
  for(const patch of [{file_id:'12'},{file_size:'7e2'},{fs:'701'},{file_size:700.02},
      {canDownload:0},{success:false},{state:false},{file_name:'other'},{url:{url:target,allowDownload:false}}]){
    await assert.rejects(request(shared,patch),/不匹配|授权/)
  }
  await assert.rejects(request(shared,{file_size:false},{},{...original,bytes:0}),/不匹配/)
  await assert.rejects(request(shared,{},{},{...original,downloadBlocked:true}),/选择/)
  await assert.rejects(request(shared,{url:{url:'https://115.com.other.invalid/a'}}),/可信/)
})
