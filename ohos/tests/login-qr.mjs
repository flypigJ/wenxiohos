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
function run(vars={},open=true,scan=true,checking=false) {
  const page={innerWidth:1000,innerHeight:900,getComputedStyle:()=>({display:'block',opacity:1})}
  page.top=page
  const doc={
    baseURI:vars.baseURI||vars.site||site,
    querySelectorAll:s=>s==='iframe'?vars.frames||[]:s.startsWith('img')?vars.images||[]:
      s.startsWith('[id$=')?vars.qrState||[]:
      s.startsWith('input')?vars.forms||[]:vars.buttons||[],
    createElement:()=>({getContext:()=>({fillRect(){},drawImage(){}}),toDataURL:()=>vars.png||'data:image/png;base64,cXJjb2Rl'})
  }
  const inspect=new Function('window','document','location','return '+loginQrScript(vars.site||site,open,scan,checking))
  return JSON.parse(inspect(page,doc,{origin:vars.origin||vars.site||site,href:vars.href}))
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

test('only a single trusted, fully visible login frame is eligible for a snapshot after scrolling',()=>{
  const attrs={title:'登录',src:'https://pass.quark.cn/login/qr',width:330,height:420,top:720}
  const movable=element('IFRAME',{...attrs,scrollIntoView(options){
    assert.equal(options.block,'center')
    this.scrolled=true
    this.top=180
  }})
  const open=element('BUTTON',{textContent:'立即登录'})
  const scan=element('BUTTON',{textContent:'扫码登录'})
  const vars={frames:[movable],buttons:[scan,open]}
  assert.deepEqual(run({frames:[element('IFRAME',attrs)]}),{})
  assert.deepEqual(run(vars),{action:'focus'})
  assert.equal(movable.scrolled,true)
  const target=run(vars)
  assert.equal(target.frame,true)
  assert.deepEqual(frameBox(target.box,1000,900),{left:242,top:172,right:588,bottom:608})
  for (const patch of [{},{left:-10,top:25},{width:1050},{height:970},{top:NaN}]) {
    const stuck=element('IFRAME',{...attrs,...patch})
    assert.deepEqual(run({...vars,frames:[stuck]}),{})
    if (patch.width || patch.height) assert.equal(stuck.scrolled,undefined)
  }
  assert.equal(open.clicked+scan.clicked,0)
})

test('an unrelated frame or multiple frames never trigger fallback clicks, scrolling or nested clicks',()=>{
  const attrs={title:'登录',src:'https://pass.quark.cn/login/qr',top:740,width:330,height:420}
  const frame=element('IFRAME',attrs)
  const nested=element('BUTTON',{textContent:'扫码登录'})
  const same=element('IFRAME',{...attrs,src:site+'/login',contentDocument:{
    location:{origin:site},querySelectorAll:s=>s.startsWith('button')?[nested]:[]
  }})
  const start=element('BUTTON',{textContent:'立即登录'})
  const scan=element('BUTTON',{textContent:'二维码登录'})
  const third=element('IFRAME',{...attrs,src:'https://example.org/login'})
  const injected=element('IFRAME',{...attrs,srcdoc:'<button>扫码登录</button>'})
  const unrelated=element('IFRAME',{...attrs,src:site+'/settings',title:'设置'})
  const relative=element('IFRAME',{...attrs,src:'/login',top:150})
  assert.deepEqual(run({frames:[relative],baseURI:'https://example.org/'}),{})
  const captcha=element('IFRAME',{...attrs,src:'https://pass.quark.cn/login/captcha',top:150})
  for (const frames of [[third],[injected],[unrelated],[captcha],[frame,third],[frame,frame],[same,frame]]) {
    assert.deepEqual(run({frames,buttons:[start,scan]}),{})
    assert.deepEqual(run({frames,buttons:[start]}),{})
    for (const item of frames) assert.equal(item.scrolled,undefined)
  }
  assert.equal(start.clicked+scan.clicked+nested.clicked,0)
})

test('desktop search boxes do not block opening login and field values are never inspected',()=>{
  const start=element('BUTTON',{textContent:'立即登录'})
  for (const attributes of [{type:'search'},{type:'text',role:'searchbox'},{type:'text',placeholder:'搜索我的网盘'}]) {
    const search=element('INPUT',attributes)
    Object.defineProperty(search,'value',{get(){assert.fail('unexpected field read')}})
    const form=element('FORM',{role:'search',querySelectorAll:()=>[search]})
    assert.deepEqual(run({forms:[search],buttons:[start]}),{action:'open'})
    assert.deepEqual(run({forms:[search,form],buttons:[start]}),{action:'open'})
  }
  assert.equal(start.clicked,6)
})

test('password, OTP, mixed, unknown and dialog controls still block opening login',()=>{
  const start=element('BUTTON',{textContent:'登录'})
  const search=element('INPUT',{type:'search'})
  for (const attrs of [{type:'password'},{autocomplete:'one-time-code'},{type:'text'},
    {type:'search',name:'otp'},{type:'text',role:'searchbox',placeholder:'输入验证码'},
    {type:'text',placeholder:'搜索账号登录'},{type:'password',placeholder:'搜索'}]) {
    const field=element('INPUT',attrs)
    const form=element('FORM',{role:'search',querySelectorAll:()=>[search,field]})
    assert.deepEqual(run({forms:[field],buttons:[start]}),{})
    assert.deepEqual(run({forms:[form],buttons:[start]}),{})
  }
  for (const field of [element('FORM'),element('DIV',{role:'dialog'})]) {
    assert.deepEqual(run({forms:[field],buttons:[start]}),{})
  }
  assert.equal(start.clicked,0)
})

test('labels cannot turn a confirmation, consent or form submission into an eligible QR control',()=>{
  const parent=element('BUTTON',{textContent:'同意并登录'})
  for (const label of ['登录','扫码登录']) {
    for (const attrs of [{textContent:'确认登录并授权'},{textContent:'Approve sign in'},
      {textContent:label,formaction:'/login'},{textContent:label,type:'submit'},{textContent:label,form:{}},
      {textContent:label,'aria-disabled':'true'},{textContent:label,closest:s=>s.startsWith('button,')?parent:null}]) {
      const button=element('BUTTON',{'aria-label':label,...attrs})
      assert.deepEqual(run({buttons:[button]}),{})
      assert.equal(button.clicked,0)
    }
  }
})

test('Xunlei account center is limited to its exact login page, never an additional frame host',()=>{
  const origin='https://i.xunlei.com',login=origin+'/center/account/personal/login/'
  const address=login+'?redirect_url=https%3A%2F%2Fpan.xunlei.com%2F'
  const button=element('BUTTON',{textContent:'扫码登录'})
  assert.equal(loginOrigin('xunlei',address),origin)
  assert.equal(loginOrigin('quark',address),'')
  assert.deepEqual(run({site:origin,href:address,buttons:[button]}),{action:'scan'})
  for(const href of [origin,login+'extra',login+'?redirect_url=https://example.org',address+'&token=1',
    'https://i.xunlei.com.example.org/center/account/personal/login/',origin+'/center/account/']) {
    assert.equal(loginOrigin('xunlei',href),'')
    assert.deepEqual(run({site:origin,href,buttons:[button]}),{})
  }
  const frame=element('IFRAME',{title:'登录',src:address,width:330,height:420})
  assert.deepEqual(run({site:'https://pan.xunlei.com',frames:[frame],buttons:[button]}),{})
  assert.equal(button.clicked,1)
})

test('Baidu accepts its official QR image only and skips verification, consumed or expired codes',()=>{
  const page='https://pan.baidu.com', address='https://passport.baidu.com/v2/api/qrcode'
  const qr={class:'other tang-pass-qrcode-img',src:address+'?id=synthetic'}
  const image=element('IMG',qr)
  for (const origin of [page,'https://passport.baidu.com']) {
    const valid=run({site:origin,images:[image]})
    assert.match(valid.png,/^data:image\/png/)
    assert.equal(JSON.stringify(valid).includes('synthetic'),false)
  }
  for(const state of ['QrcodeSuccess','QrcodeRisk','QrcodeError','QrcodeRefresh']) {
    const marker=element('DIV',{id:'login__'+state})
    assert.deepEqual(run({site:page,images:[image],qrState:[marker]}),{})
    marker.width=0
    assert.match(run({site:page,images:[image],qrState:[marker]}).png,/^data:image\/png/)
  }
  for (const attrs of [{class:'not-tang-pass-qrcode-img'},{alt:'图形验证码'},{src:address+'/preview'},
    {src:'https://passport.baidu.com/v2/api/captcha'},{src:'https://passport.baidu.com.example.org/v2/api/qrcode'},
    {src:'https://passport.baidu.com:444/v2/api/qrcode'},{src:'https://x@passport.baidu.com/v2/api/qrcode'},
    {src:'http://passport.baidu.com/v2/api/qrcode'},{currentSrc:'https://example.org/qr'}]) {
    const candidate=element('IMG',{...qr,title:'扫码登录',...attrs})
    assert.deepEqual(run({site:page,images:[candidate]}),{})
  }
  assert.deepEqual(run({images:[element('IMG',{...qr,title:'扫码登录'})]}),{})
})

test('a login image checks the requested and rendered source independently, including wrappers and relative paths',()=>{
  const official='https://pass.quark.cn/login/qr'
  const image=changes=>element('IMG',{class:'login-qrcode',src:official,...changes})
  for(const address of ['https://other.invalid/login/qr','https://pass.quark.cn.invalid/login',
    'https://pass.quark.cn@other.invalid/q','https://user@pass.quark.cn/q','https://pass.quark.cn:8443/q',
    'https://passport.baidu.com/login/qr','http://pass.quark.cn/login','blob:https://other.invalid/123',
    '//other.invalid/qr','data:text/html,login']){
    for(const changes of [{src:address},{currentSrc:address}]){
      const img=image(changes)
      const wrap=element('DIV',{class:'login-qrcode',contains:e=>e===img,querySelectorAll:()=>[img]})
      assert.deepEqual(run({images:[img]}),{})
      assert.deepEqual(run({images:[wrap,img]}),{})
    }
  }
  assert.deepEqual(run({baseURI:'https://other.invalid/',images:[image({src:'/login'})]}),{})
  for(const valid of [official,'/login','blob:'+site+'/image-id','data:image/png;base64,cXJjb2Rl']) {
    assert.ok(run({images:[image({src:valid})]}).png)
  }
  assert.ok(run({site:'https://115.com',images:[image({src:'https://qrcodeapi.115.com/login/qrcode'})]}).png)
  assert.deepEqual(run({images:[image({src:'https://qrcodeapi.115.com/login/qrcode'})]}),{})
})

test('checking the displayed code is passive and notices expired, replaced or consumed images',()=>{
  const input={images:[element('CANVAS',{class:'login-qrcode'})]}
  const first=run(input)
  assert.ok(first.stamp)
  const check=vars=>run(vars,false,false,true)
  assert.equal(check(input).stamp,first.stamp)
  assert.equal(check(input).png,undefined)
  assert.notEqual(check({...input,png:'data:image/png;base64,Y2hhbmdlZA=='}).stamp,first.stamp)
  const source='https://passport.baidu.com/v2/api/qrcode?sign='
  const baidu=sign=>({site:'https://pan.baidu.com',images:[element('IMG',{class:'tang-pass-qrcode-img',src:source+sign})]})
  const preview=run(baidu('value1'))
  assert.notEqual(check(baidu('value2')).stamp,preview.stamp)
  assert.equal(JSON.stringify(check(baidu('value1'))).includes('value1'),false)
  assert.deepEqual(check({...baidu('value1'),qrState:[element('DIV',{id:'QrcodeSuccess'})]}),{})
  for (const textContent of ['二维码已过期','扫码成功','二维码已失效','QR code expired']) {
    const parent=element('DIV',{class:'login',textContent})
    assert.deepEqual(run({images:[element('CANVAS',{class:'login-qrcode',parentElement:parent})]}),{})
  }
  const button=element('BUTTON',{textContent:'扫码登录'})
  const qr=element('IFRAME',{title:'登录',src:'https://pass.quark.cn/login',top:760,width:330,height:420})
  assert.deepEqual(check({frames:[qr],buttons:[button]}),{})
  assert.equal(qr.scrolled,undefined)
  assert.equal(button.clicked,0)
})

test('a refreshed inline QR changes its stamp without exposing any SVG data',()=>{
  for(const wrapped of [false,true]){
    const qr=element('svg',{class:'login-qrcode',outerHTML:'<svg><path d="M10 10H20"/></svg>'})
    const wrap=element('DIV',{class:'login-qrcode',contains:e=>e===qr,
      querySelectorAll:selector=>selector==='svg'?[qr]:[]})
    const page={images:wrapped?[wrap]:[qr]}
    const initial=run(page)
    const check=()=>run(page,false,false,true)
    assert.ok(initial.stamp)
    assert.equal(check().stamp,initial.stamp)
    qr.outerHTML='<svg><path d="M70 10H20"/></svg>'
    const replaced=check()
    assert.ok(replaced.stamp)
    assert.notEqual(replaced.stamp,initial.stamp)
    assert.doesNotMatch(JSON.stringify(replaced),/M70|path|svg/i)
    qr.querySelector=()=>({tagName:'animate'})
    assert.deepEqual(check(),{})
    delete qr.querySelector
    qr.outerHTML='x'.repeat(800001)
    assert.deepEqual(check(),{})
    delete qr.outerHTML
    assert.deepEqual(check(),{})
  }
})

test('a nested login drawing wins over a better labeled wrapper and siblings are ambiguous',()=>{
  const wrap=element('DIV',{class:'login-qrcode',contains:e=>e===canvas||e===other,
    closest:s=>s.startsWith('[role=dialog]')?wrap:null})
  const canvas=element('CANVAS',{closest:s=>s.startsWith('[role=dialog]')?wrap:null})
  const other=element('CANVAS',{closest:s=>s.startsWith('[role=dialog]')?wrap:null})
  const scene={images:[wrap,canvas]}
  assert.ok(run(scene).png)
  assert.notEqual(run({...scene,png:'data:image/png;base64,bmV3'},false,false,true).stamp,run(scene).stamp)
  assert.deepEqual(run({images:[wrap,canvas,other]}),{})
})
