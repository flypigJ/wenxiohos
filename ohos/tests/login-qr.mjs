import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source=readFileSync(new URL('../entry/src/main/ets/cloud/LoginQr.ts',import.meta.url),'utf8')
  .replace(/^import .+$/gm,'').replace(/^export /gm,'')
const {loginOrigin,loginQrScript,frameBox}=new Function(stripTypeScriptTypes(source,{mode:'transform'})+
  '\nreturn {loginOrigin,loginQrScript,frameBox}')()

function element(tag,fields={}) {
  const e={
    isConnected:true,tagName:tag,clicked:0,top:100,left:250,width:120,height:120,
    textContent:'',getAttribute:key=>fields[key]||null,
    getBoundingClientRect(){return {width:this.width,height:this.height,left:this.left,top:this.top}},
    click(){this.clicked++},closest(sel){return sel.startsWith('form,')&&fields.form?{}:null},
    scrollIntoView(){this.scrolled=true}
  }
  return Object.assign(e,fields)
}

const site='https://pan.quark.cn'
function run(vars={},open=true,scan=true) {
  const page={innerWidth:1000,innerHeight:900,getComputedStyle:()=>({display:'block',opacity:1})}
  page.top=page
  const doc={
    querySelectorAll:s=>s==='iframe'?vars.frames||[]:s.startsWith('img')?vars.images||[]:
      s.startsWith('input')?vars.forms||[]:vars.buttons||[],
    createElement:()=>({getContext:()=>({fillRect(){},drawImage(){}}),toDataURL:()=>'data:image/png;base64,cXJjb2Rl'})
  }
  const inspect=new Function('window','document','location','return '+loginQrScript(site,open,scan))
  return JSON.parse(inspect(page,doc,{origin:vars.origin||site}))
}

test('QR discovery is restricted to the requested official login site and never submits forms',()=>{
  assert.equal(loginOrigin('quark',site+'/'),site)
  for(const u of [site+'.example.org/a',site+'@example.org/',site+':8443/','http://pan.quark.cn/','https://drive.uc.cn']) {
    assert.equal(loginOrigin('quark',u),'')
  }
  const button=element('BUTTON',{textContent:'登录',form:true})
  assert.deepEqual(run({buttons:[button]}),{})
  const confirmation=element('BUTTON',{textContent:'确认登录'})
  assert.deepEqual(run({buttons:[confirmation]}),{})
  const scan=element('BUTTON',{textContent:'扫码登录'})
  assert.deepEqual(run({buttons:[scan],origin:'https://example.org'}),{})
  assert.equal(button.clicked+confirmation.clicked+scan.clicked,0)
})

test('one native action opens the official sign-in panel then switches to its scan tab only once',()=>{
  const start=element('BUTTON',{textContent:'立即登录'})
  const scan=element('SPAN',{textContent:'二维码登录'})
  assert.equal(run({buttons:[start]}).action,'open')
  assert.deepEqual(run({buttons:[start]},false),{})
  assert.equal(run({buttons:[scan,start]},false).action,'scan')
  assert.deepEqual(run({buttons:[scan,start]},false,false),{})
  assert.equal(start.clicked,1)
  assert.equal(scan.clicked,1)
})

test('uses the original rendered QR even when the page is shrunk and ignores the app download code',()=>{
  const ad=element('IMG',{alt:'扫码下载APP',class:'qrcode'})
  const qr=element('CANVAS',{class:'qr-login',width:192,height:192})
  const button=element('BUTTON',{textContent:'立即登录'})
  assert.deepEqual(run({images:[ad]}),{})
  const target=run({images:[ad,qr],buttons:[button]})
  assert.equal(button.clicked,0)
  assert.match(target.png,/^data:image\/png/)
  assert.equal(target.box.left,0.25)
  assert.deepEqual(frameBox(target.box,1000,900),{left:242,top:92,right:450,bottom:300})
  assert.equal(frameBox({...target.box,right:2},1000,900),undefined)
  assert.equal(frameBox({...target.box,top:NaN},1000,900),undefined)
  const frame=element('IFRAME',{title:'登录',src:'https://pass.quark.cn/login/qr',width:330,height:420})
  assert.equal(run({frames:[frame]}).frame,true)
  assert.deepEqual(run({frames:[frame,frame]}),{})
})

test('a login label never authorizes another platform, a blank page or injected QR frame',()=>{
  for (const src of ['', 'about:blank','javascript:void(0)','data:text/html,login','http://pass.quark.cn/login',
    'https://passport.baidu.com/login','https://pass.quark.cn@unrelated.example/login',
    'https://pass.quark.cn.unrelated.example/login','https://pass.quark.cn:444/login','https://pan.quark.cn/download/']) {
    const frame=element('IFRAME',{title:'登录',src,width:330,height:420})
    assert.deepEqual(run({frames:[frame]}),{},src)
  }
})

test('a public QR, follow or download banner cannot win over the actual sign-in control',()=>{
  for(const alt of ['关注公众号','扫码关注','扫码加群','下载客户端','扫码分享','获取优惠券','']) {
    const banner=element('CANVAS',{class:'qrcode',alt})
    const open=element('BUTTON',{textContent:'立即登录'})
    assert.equal(run({images:[banner],buttons:[open]}).action,'open',alt)
    assert.equal(open.clicked,1)
  }
  const ordinary=element('SPAN',{textContent:'二维码'})
  assert.deepEqual(run({buttons:[ordinary]}),{})
  assert.equal(ordinary.clicked,0)
})

test('a login dialog qualifies its own QR, but independent candidates are ambiguous',()=>{
  const parent=element('DIV',{class:'login-dialog',textContent:'请扫码登录'})
  const login=element('CANVAS',{class:'qrcode',parentElement:parent})
  const other=element('IMG',{class:'login-qr',top:300})
  assert.match(run({images:[login]}).png,/^data:image\/png/)
  assert.deepEqual(run({images:[login,other]}),{})
  const small=element('IMG',{width:42,height:42,naturalWidth:192,naturalHeight:192,alt:'扫码登录'})
  assert.match(run({images:[small]}).png,/^data:image\/png/)
})
