import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
const compile = (source, depends, names) => {
  const code = source.replace(/^import .+$/gm, '').replace(/^export /gm, '')
  return new Function(...Object.keys(depends), stripTypeScriptTypes(code, {mode:'transform'}) +
    '\nreturn {' + names + '}')(...Object.values(depends))
}
const methods = (source, names) => names.map(name => {
  const start = source.search(new RegExp('^  (?:private |static )?(?:async )?' + name + '\\(', 'm'))
  assert.ok(start >= 0, name)
  return source.slice(start,source.indexOf('\n  }',start)+4)
}).join('\n')
const store = read('cloud/AccountStore.ets')
const check = read('cloud/DriveLogin.ets')
const page = read('pages/Index.ets')
const picker = read('cloud/AccountPicker.ets')

test('the real picker list distinguishes a user note from an automatic nickname, including an old nameless profile',async()=>{
  const book = {webRemoved:true,active:'a',entries:[
    {id:'a',label:'出差',custom:true,login:{}},
    {id:'b',label:'自动名称',nickname:'自动名称',login:{}}
  ]}
  const {AccountStore}=compile('class AccountStore { static book(){return book}\n'+
    methods(store,['list'])+'\n}',{book},'AccountStore')
  const rows = await AccountStore.list('quark')
  assert.deepEqual(rows.map(row=>row.custom),[true,false])
  assert.ok(!rows.some(row=>'login' in row))
})

function fixture() {
  const providers = ['quark','uc','baidu'].map(id=>({id,label:id}))
  const pending=[], reads=[], versions=new Map(), expired=new Set()
  const AccountStore={
    list:id=>new Promise(resolve=>reads.push({id,resolve})),
    watching(id){const rev=versions.get(id);return ()=>versions.get(id)===rev},
    expired:id=>expired.has(id)
  }
  const DriveLogin={presence(id,last,quota,force,failed){
    return new Promise(resolve=>pending.push({id,force,done(status,used){
      if(used!==undefined)quota(id,used,100)
      resolve(status)
    },fail(){failed();resolve(last==='已登录'?undefined:'待验证')}}))
  }}
  const code = [read('cloud/AccountGroups.ts'), read('cloud/DriveLayout.ts'),read('cloud/DriveOverview.ets'),
    'class Index {',methods(page,['makeGroups','refreshAccounts','noteLogin','setCapacity','usageText']),
    '}'].join('\n')
  const {Index,DriveOverview,DriveStatus,Presence,profileCaption}=compile(code,{
    providers,AccountStore,DriveLogin,displaySize:String,nativeManagement:()=>true,
    TemporaryCopies:{schedule(){}},UploadQueue:{refreshCopies(){}}
  },'Index,DriveOverview,DriveStatus,Presence,profileCaption')
  const profiles=new Map(), phases=new Map()
  const view=Object.assign(new Index(),{
    tab:1,page:'',managing:false,filter:'',quotas:new Map(),profiles,
    loginState:new DriveStatus(),layout:{order:providers.map(p=>p.id),hidden:['baidu']},
    overview:new DriveOverview((id,rows)=>profiles.set(id,rows),(id,phase)=>phases.set(id,phase))
  })
  return {view,profiles,phases,reads,versions,pending,expired,providers,profileCaption,...Presence}
}

test('only notes identify a lone account on the home page and labels distinguish multiple profiles safely',()=>{
  const {profileCaption}=fixture()
  const one={id:'a',title:'12345678901',selected:true,expired:false}
  const two={id:'b',title:'x@example.invalid',selected:false,expired:false}
  assert.equal(profileCaption([one]),'')
  assert.equal(profileCaption([{...two,selected:true}]),'')
  assert.equal(profileCaption([{...one,title:'学习',custom:true}]),'学习')
  const first=profileCaption([one,two])
  const second=profileCaption([{...one,selected:false},{...two,selected:true}])
  assert.ok(first && second && first!==second)
  assert.doesNotMatch(first+second,/12345678901|@|example/)
  assert.match(profileCaption([{...one,expired:true}]),/过期/)
  assert.match(profileCaption([{...one,selected:false},two]),/选择/)
})

test('single drive retry suppresses duplicate touches, keeps other probes and discards its superseded quota',async()=>{
  const {view,pending,providers,phases,Active}=fixture()
  view.noteLogin('quark',Active)
  const all=view.refreshAccounts()
  const one=view.refreshAccounts(true,providers[0])
  const duplicate=view.refreshAccounts(true,providers[0])
  assert.deepEqual(pending.map(x=>[x.id,x.force]),[['quark',false],['uc',false],['quark',true]])
  assert.equal(phases.get('quark'),'loading')
  pending[2].done(Active,49)
  await Promise.all([one,duplicate])
  assert.equal(view.usageText('quark'),'49 / 100')
  pending[1].done(Active,31)
  pending[0].done(Active,98)
  await all
  assert.equal(view.usageText('uc'),'31 / 100')
  assert.equal(view.usageText('quark'),'49 / 100')
  assert.equal(phases.get('quark'),'')
})

test('a global pull during a manual retry leaves that drive alone, reports failures and retains only the same owner quota',async()=>{
  const {view,pending,providers,phases,Active,versions}=fixture()
  view.noteLogin('quark',Active)
  view.setCapacity('quark',17,100)
  const retry=view.refreshAccounts(true,providers[0])
  const all=view.refreshAccounts(true)
  assert.deepEqual(pending.map(x=>x.id),['quark','uc'])
  pending[0].fail()
  pending[1].done(Active,22)
  await Promise.all([retry,all])
  assert.equal(view.usageText('quark'),'17 / 100')
  assert.equal(phases.get('quark'),'failed')
  assert.equal(view.loginState.state('quark'),Active)
  const next=view.refreshAccounts(true,providers[0])
  pending[2].done(Active,33)
  await next
  assert.equal(phases.get('quark'),'')
  assert.equal(view.usageText('quark'),'33 / 100')
  versions.set('quark',1)
  assert.equal(view.usageText('quark'),'')
  view.noteLogin('quark',Active)
  assert.equal(view.quotas.has('quark'),false)
})

test('switch, expiry and reset suppress stale card updates even when provider and owner return',async()=>{
  for (const change of ['switch','reset','expiry']) {
    const {view,pending,providers,phases,Active,Check,profiles,versions,reads,expired}=fixture()
    view.noteLogin('quark',Active)
    view.setCapacity('quark',17,100)
    const retry=view.refreshAccounts(true,providers[0])
    const oldRead=reads.at(-1)
    if(change==='switch'){
      versions.set('quark',2)
      view.noteLogin('quark',Check)
    }else if(change==='reset'){
      view.overview.reset()
      view.loginState.reset()
      view.quotas.clear()
      profiles.clear()
      phases.clear()
    }else{
      versions.set('quark',1)
      expired.add('quark')
    }
    oldRead.resolve([{id:'a',title:'old'}])
    pending[0].done(change==='expiry'?Check:Active,90)
    await retry
    assert.equal(view.usageText('quark'),'')
    assert.equal(view.quotas.has('quark'),false)
    assert.ok(!profiles.get('quark')?.length)
    assert.ok(!phases.get('quark'))
    if(change==='expiry') assert.equal(view.loginState.state('quark'),Check)
  }
})

test('a renamed or removed profile cannot be resurrected by a late browser account listing',async()=>{
  const {view,reads,profiles}=fixture()
  const old=view.overview.read('quark')
  const fresh=view.overview.read('quark')
  reads[1].resolve([{id:'b',title:'工作',custom:true}])
  await fresh
  reads[0].resolve([{id:'a',title:'old'}])
  await old
  assert.deepEqual(profiles.get('quark').map(x=>x.id),['b'])
})

test('a switch in the microtask after a manual reply cannot publish the former owner quota',async()=>{
  const {view,pending,providers,Active,Check,versions}=fixture()
  view.noteLogin('quark',Active)
  const retry=view.refreshAccounts(true,providers[0])
  pending[0].done(Active,77)
  await Promise.resolve()
  versions.set('quark',2)
  view.noteLogin('quark',Check)
  await retry
  assert.equal(view.usageText('quark'),'')
  assert.equal(view.loginState.state('quark'),Check)
})

test('a replacement after a full-scan reply and before publication never receives the previous quota',async()=>{
  const {view,pending,Active,Check,versions}=fixture()
  const all=view.refreshAccounts()
  pending[0].done(Active,77)
  await Promise.resolve()
  versions.set('quark',2)
  pending[1].done(Active,33)
  await all
  assert.equal(view.usageText('quark'),'')
  assert.equal(view.loginState.state('quark'),Check)
  assert.equal(view.usageText('uc'),'33 / 100')
})

function management(){
  let input,dialog,release
  const waiting=new Promise(resolve=>{release=resolve})
  const actions=[]
  const p={id:'quark',label:'夸克网盘'}
  const rows=[{id:'a',title:'12345678901',selected:true,expired:false},
    {id:'b',title:'学习',custom:true,selected:false,expired:false}]
  const source=[read('cloud/DriveOverview.ets'),'class Home {',
    methods(page,['manageOpen','manageLogin','driveProfiles','chooseDrive','accounts']),
    '}\nclass Picker {',methods(picker,['current','displayed','refresh','select','relogin','forget','rename','confirm']),'}'].join('\n')
  const {Home,Picker}=compile(source,{
    AccountPicker:value=>{input=value},nativeManagement:()=>true,touchFeedback(){},$r:String,
    Presence:{Active:'active',Check:'check',Off:'off'},
    AccountStore:{select:async(_p,id)=>{actions.push(['switch',id]);await waiting},
      forget:async(_p,id)=>{actions.push(['forget',id]);await waiting},
      rename:async(_p,id,name)=>{actions.push(['rename',id,name]);await waiting},
      watching:()=>()=>true,expired:()=>false,canRelogin:()=>true}
  },'Home,Picker')
  const view=Object.assign(new Home(),{
    tab:1,page:'',managing:true,accountRound:4,accountSheet:false,profiles:new Map([[p.id,rows]]),
    loginState:{state:()=> 'off'},drive:(_p,manage,add,id)=>actions.push(['drive',manage,add,id]),
    noteLogin:(id,state)=>actions.push(['changed',id,state]),
    refreshAccounts:(force,provider)=>actions.push(['refresh',provider.id,force]),
    overview:{read:id=>actions.push(['read',id])},
    getUIContext:()=>({showAlertDialog:spec=>{dialog=spec}})
  })
  view.driveProfiles(p)
  const list=Object.assign(new Picker(),input,{closed:false,working:false,getUIContext:view.getUIContext})
  return {view,p,rows,list,actions,release,dialog:()=>dialog}
}

test('an inline switch stays in management, refreshes only the chosen platform and rejects old buttons',async()=>{
  const {view,rows,list,actions,release}=management()
  const first=list.select(rows[1])
  await list.select(rows[1])
  release()
  await first
  assert.equal(view.managing,true)
  assert.deepEqual(actions,[['switch','b'],['changed','quark','check'],['refresh','quark',true]])
  list.profiles=[rows[0]]
  await list.select(rows[1])
  assert.equal(actions.length,3)
  view.managing=false
  await list.select(rows[0])
  assert.equal(actions.length,3)
})

test('inline rename, sign-out and expired-account taps act on the intended profile only',async()=>{
  for(const op of ['rename','remove','expired','cancel']){
    const {view,rows,list,actions,release,dialog}=management()
    release()
    if(op==='rename'){
      list.editing='b'
      list.draft=' 新备注 '
      await list.rename(rows[1])
      assert.deepEqual(actions,[['rename','b','新备注'],['read','quark']])
    }else if(op==='expired'){
      rows[1].expired=true
      await list.select(rows[1])
      assert.deepEqual(actions,[['drive',true,true,'b']])
    }else{
      list.confirm(rows[0])
      assert.doesNotMatch(dialog().title,/12345678901/)
      assert.equal(actions.length,0)
      if(op==='cancel')view.accountRound++
      dialog().secondaryButton.action()
      await new Promise(resolve=>setImmediate(resolve))
      assert.deepEqual(actions,op==='cancel'?[]:[['forget','a'],['changed','quark','off']])
    }
  }
})

test('an unsigned provider still asks before opening login, and the management path opens its picker',()=>{
  const {view,p,actions,dialog}=management()
  view.managing=false
  view.chooseDrive(p)
  assert.equal(actions.length,0)
  assert.match(dialog().title,/登录/)
  dialog().secondaryButton.action()
  assert.deepEqual(actions,[['drive',true,undefined,undefined]])
  view.managing=true
  view.chooseDrive(p)
  assert.equal(view.accountSheet,true)
  assert.equal(view.accountProvider,p)
})

test('real login check distinguishes network failure, explicit expiry and a replaced web account',async()=>{
  for(const scenario of ['network','expiry','replacement','cached']){
    let credential='a', failures=0, expires=0, closed=0
    const {DriveLogin,Presence}=compile(read('cloud/AccountGroups.ts')+'\nclass DriveLogin {\n'+
      methods(check,['expired','presence'])+'\n}',{
        AccountStore:{watching:()=>()=>true,legacy:()=>true,expired:()=>!!expires,expire:()=>{expires++}},
        checkFor:()=>({origin:'provider'}),accountCookie:async()=>credential,
        Personal:class {
          async connect(){
            if(scenario==='replacement')credential='b'
            throw Error(scenario==='expiry'?'登录已过期':'网络异常')
          }
          close(){closed++}
        }
      },'DriveLogin,Presence')
    const state=await DriveLogin.presence('quark',Presence.Active,()=>assert.fail(),scenario!=='cached',()=>failures++)
    assert.equal(state,['network','cached'].includes(scenario)?undefined:Presence.Check)
    assert.equal(failures,scenario==='network'?1:0)
    assert.equal(expires,scenario==='expiry'?1:0)
    assert.equal(closed,1)
  }
})
