import {test} from 'node:test'
import assert from 'node:assert/strict'
import {loadDrive} from './support/drive.mjs'

function setup(){
  const state={bytes:1,headers:{'Content-Range':['bytes 0-0/330543057']},statusCode:206,
    wifi:true,active:true,held:0,canceled:0,closed:0,requests:[]}
  const WifiAccess={
    acquire:async()=>{if(state.wifi)state.held++;return state.wifi},
    valid:()=>state.held>0 && state.wifi,release:async()=>{state.held--}
  }
  const rcp={Request:class{constructor(url,method,headers){Object.assign(this,{url,method,headers})}},
    createSession:options=>{assert.equal(options.requestConfiguration.transfer.autoRedirect,false)
      return {async fetch(request){
        state.requests.push(request)
        if(state.before)state.before()
        request.destination(new ArrayBuffer(state.bytes))
        if(state.canceled)throw new Error('cancel')
        return state
      },cancel(){state.canceled++},close(){state.closed++}}
    }}
  const {driveLength}=loadDrive(['../transfers/DriveLength.ets'],['driveLength'],{WifiAccess,rcp})
  state.read=(headers={},wifi=true,url='https://cdn.example.org/file')=>driveLength(url,headers,wifi,()=>state.active)
  return state
}
test('a validated one-byte response reports the full length without cookie forwarding',async()=>{
  const s=setup()
  assert.equal(await s.read({Referer:'https://www.ilanzou.com/'}),330543057)
  assert.equal(s.held,0)
  assert.equal(s.closed,1)
  assert.deepEqual(s.requests[0].headers,{Referer:'https://www.ilanzou.com/',Range:'bytes=0-0','Accept-Encoding':'identity'})
  for(const headers of [{Cookie:'a'},{Authorization:'b'},{Range:'x'},{Origin:'a\nb'}])assert.equal(await s.read(headers),undefined)
  assert.equal(await s.read({},false,'https://cdn.example.org/file?AppToken=abc'),undefined)
  s.wifi=false
  assert.equal(await s.read(),undefined)
  assert.equal(s.requests.length,1)
  assert.equal(await s.read({},false),330543057)
})
test('a full-body reply is stopped immediately, and a lost Wi-Fi route or account cannot release a length',async()=>{
  const s=setup()
  s.bytes=8192;s.statusCode=200
  assert.equal(await s.read(),undefined)
  assert.equal(s.canceled,1)
  for(const field of ['wifi','active']){
    const t=setup();t.before=()=>{t[field]=false}
    await assert.rejects(t.read(),/停止|网络/)
    assert.equal(t.held,0);assert.equal(t.closed,1)
  }
})
test('permissions, conflicting headers, compressed data and substituted HTML cannot enable parallelism',async()=>{
  for(const status of [401,403,429,503]) {
    const s=setup();s.statusCode=status
    await assert.rejects(s.read(),/拒绝/)
  }
  for(const data of [{'Content-Range':'bytes 1-1/42'},{'Content-Range':'bytes 0-0/99999999999999999'},
    {'content-range':'bytes 0-0/42'},{'Content-Type':'text/html;charset=UTF-8'},{'Content-Encoding':'gzip'},
    {'Content-Length':'2'}]) {
    const s=setup(); Object.assign(s.headers,data)
    await assert.rejects(s.read())
    assert.equal(s.held,0)
  }
})
