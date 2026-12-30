import assert from 'node:assert/strict'
import test from 'node:test'
import {readFileSync} from 'node:fs'
import {stripTypeScriptTypes} from 'node:module'

const names=['Files.ts','DirectorySearchModel.ts','Capabilities.ts','ContentLinks.ts','DownloadLink.ets']
const source=names.map(name=>readFileSync(new URL('../entry/src/main/ets/cloud/'+name,import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load=new Function('originalFile',stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {standalone,canCopyDownload,copyableOriginal}')
const {standalone,canCopyDownload}=load()
const row={id:'row',name:'item',folder:false,bytes:32,download:''}
const url='https://cdn.example.org/download/item?expires=10000&signature=ok'

test('clipboard links accept only a standalone HTTPS original, never an authenticated request',()=>{
  assert.equal(standalone({url,headers:{'User-Agent':'web'},bytes:32},row),url)
  for (const patch of [{fast:true},{bytes:35},{headers:{Authorization:'account'}},{headers:{cookie:'account'}},
    {url:'http://example.org/item'},{url:'https://user@cdn.example.org/item'},
    {url:url+'&token=value'},{url:url+'&redirect=%253Fbduss%253Dvalue'},
    {url:url+'&appToken=value'},{url:url+'&passcode=value'},{url:url+'&access_token=value'}]){
    assert.equal(standalone({url,headers:{},...patch},row),'')
  }
  for (const field of ['downloadBlocked','space','folder'])assert.equal(canCopyDownload('quark',true,{...row,[field]:true}),false)
  assert.equal(canCopyDownload('aliyun',false,row),false)
})

test('copy refreshes the original chain and cannot fall through to cloud writes or another account',async()=>{
  for (const mode of ['personal','guest','changed','stale','denied','cancelled','conflict']){
    let current=true
    const events=[]
    const parent={id:'p',name:'p',folder:true,bytes:0}
    const fresh={...row,grant:'current'}
    const api={
      list:async id=>{
        events.push('read')
        if(id==='p')return [mode==='denied'?{...fresh,downloadBlocked:true}:fresh]
        return [mode==='changed'?{...parent,name:'other'}:parent]
      },
      prepareDownload:async(id,targets)=>{
        assert.equal(id,'p'); events.push('prepare')
        return mode==='conflict'?[{...fresh,id:'other'}]:targets
      }}
    const {copyableOriginal}=load(async(platform,file)=>{
      events.push('issue')
      assert.equal(file.grant,'current')
      if(mode==='cancelled')current=false
      return {url,headers:{}}
    })
    const call=copyableOriginal('quark',row,[parent],api,mode==='personal'?api:undefined,
      ()=>current&&mode!=='stale')
    if(['personal','guest'].includes(mode))assert.equal(await call,url)
    else await assert.rejects(call)
    if(mode==='personal')assert.deepEqual(events,['read','read','issue'])
    if(mode==='guest')assert.deepEqual(events,['read','read','prepare','issue'])
    if(['changed','stale','denied','conflict'].includes(mode))assert.ok(!events.includes('issue'))
  }
})
