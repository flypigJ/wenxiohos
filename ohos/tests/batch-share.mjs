import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

// Load the sheet handlers and their actual coordinator without ArkUI or a drive.
const source = name => readFileSync(new URL('../entry/src/main/ets/cloud/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const page = source('CloudPanel.ets')
const method = name => {
  const pos = page.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(pos >= 0, name)
  return page.slice(pos, page.indexOf('\n  }', pos) + 4)
}
const methods = ['action','liveFile','checkedWrite<T>','sendShare','shareReady','chooseSharePeriod','shareChoiceLabels','shareButtonLabel',
  'startIndividual','stopIndividual','copyIndividual','canShare','readOnly',
  'parent','presentSheet','closeSheet','finishSheet','clearSelection'].map(method).join('\n')
const expiry = source('DriveLogin.ets').match(/  static expired\(err: Error\)[^]*?\n  }/)[0]
const caps = ['../core/Providers.ts','../core/Links.ts','ShareCapabilities.ts'].map(source).join('\n')
const fileKey = source('Files.ts').match(/function fileKey\([^]*?\n\}/)[0]
const body = caps + '\n' + fileKey + '\n' + source('BatchShare.ets') + '\nclass DriveLogin {\n' + expiry +
  '\n}\nclass Panel {\n' + methods + '\n}'
const load = new Function('AccountStore','touchFeedback',stripTypeScriptTypes(body,{mode:'transform'}) + '\nreturn new Panel()')
const receipt = i => '文件 '+i+'\nhttps://example.invalid/'+i+'\n提取码：Ab12'

test('copy titles cannot add another address or turn an open link into a password-protected one',()=>{
  const {parseLinks,shareText,batchShareText}=new Function(stripTypeScriptTypes(body,{mode:'transform'})+
    '\nreturn {parseLinks,shareText,batchShareText}')()
  const link='https://pan.quark.cn/s/actual'
  assert.equal(shareText('周末游',link),'周末游\n'+link)
  const other='https://mypikpak.com/s/next'
  for(const title of ['提取码：q123','照片 密码a123.zip','假期 pan.baidu.com/s/unrelated','https://pan.quark.cn/s/unrelated']) {
    assert.equal(shareText(title,link),link)
    const text=batchShareText({entries:[{name:title,link},{name:'电影',link:other+' 提取码：x1Y2345678'}]},-1)
    assert.deepEqual(parseLinks(text).map(item=>[item.url,item.code]),[[link,''],[other,'x1Y2345678']])
  }
})

function fixture(platform = 'quark', count = 3) {
  const ct = platform === 'ctfile'
  const web = ct || platform === 'lanzou'
  const state = { valid:true, errors:[], writes:[], copies:[], closed:0, redirects:0, space:'7', copyOK:true }
  const files = Array.from({length:count}, (_,i) => ({
    id: (web || platform === 'feijipan' ? (i ? 'f' : 'd') + (ct ? '' : ':') : '') + String(i+1),
    name:'文件 ' + (i+1), bytes:i*123, folder:!i, download:'', spaceId:ct?'7':undefined, modified:99
  }))
  state.live = files.map(row => ({...row})).reverse()
  const submit = async (type, ...args) => {
    state.writes.push([type,...args])
    const pos = state.writes.length
    await state.onSubmit?.(pos)
    return 'https://example.invalid/' + (state.duplicate ? 1 : pos) + (args[3]?.access==='public'?'':' 提取码：Ab12')
  }
  const isolated = {
    list:async () => { await state.onList?.(); return state.live },
    connect:async () => {}, uploadSpace:() => state.space,
    shareBatch:(...args) => submit('timed',...args),
    shareLink:(...args) => submit('web',...args),
    close:() => { state.closed++ }
  }
  const account = { forkReader:()=>isolated, uploadSpace:()=>'7',shareLink:(...args)=>submit('web',...args),
    shareBatch:(...args)=>submit('merged',...args), close:()=>assert.fail('the directory must stay open') }
  const panel = Object.assign(load({watching:()=>()=>state.valid},()=>{}),{
    account, drive:true, link:{platform}, stack:[], items:files, pending:false, disposed:false, mode:'',
    sheetVisible:false, listingCurrent:()=>state.valid, initialCode:()=>web || platform==='tianyi'?'':'Ab12',
    expired:owner=>{assert.equal(owner,account);state.redirects++},
    onCopy:async value=>{state.copies.push(value);if(state.throwCopy)throw Error('clipboard');return state.copyOK},
    toast:message=>state.errors.push(message), failure:err=>state.errors.push(err.message)
  })
  panel.action('分享', files)
  return { panel, state, files }
}

test('small selections still merge by default, individual links are sequential and copied only on demand', async () => {
  const merged = fixture()
  assert.equal(merged.panel.separateShares, false)
  await merged.panel.sendShare()
  assert.equal(merged.state.writes.length,1)
  assert.equal(merged.state.writes[0][0],'merged')
  const {panel,state,files} = fixture()
  panel.separateShares = true
  let resume
  const first = Promise.withResolvers()
  state.onSubmit = async i => { if (i===1) { first.resolve(); await new Promise(r=>{resume=r}) } }
  const pending = panel.sendShare()
  await first.promise
  await panel.sendShare()
  assert.equal(state.writes.length,1)
  resume()
  await pending
  await panel.sendShare()
  assert.deepEqual(state.writes,files.map(file=>['timed',[file],'Ab12',7,{access:'private'}]))
  assert.equal(state.closed,1)
  assert.deepEqual(state.copies,[])
  state.throwCopy = true
  await panel.copyIndividual()
  state.throwCopy = false
  await panel.copyIndividual()
  assert.equal(state.copies[0],state.copies[1])
  assert.deepEqual(state.copies[1].split('\n\n'),[1,2,3].map(receipt))
  await panel.copyIndividual(1)
  assert.equal(state.copies[2],receipt(2))
  assert.equal(state.writes.length,3)
  panel.finishSheet()
  await panel.copyIndividual()
  assert.equal(state.copies.length,3)
  assert.equal(panel.shareReport,undefined)
})

test('individual-only options respect server-generated codes, CT defaults, existing Lanzou links and merge limits', async () => {
  for (const [platform,n] of [['ctfile',2],['lanzou',2],['feijipan',6],['tianyi',2]]) {
    const {panel,state,files} = fixture(platform,n)
    assert.equal(panel.sheetVisible,true)
    if (platform==='tianyi') panel.separateShares=true
    assert.equal(panel.separateShares,true)
    await panel.sendShare()
    assert.deepEqual(state.writes,files.map(file=>platform==='ctfile'||platform==='lanzou' ?
      ['web','0',file,'',false] : ['timed',[file],platform==='tianyi'?'':'Ab12',7,{access:platform==='tianyi'?'server':'private'}]))
    assert.deepEqual(state.copies,[])
  }
})

test('default title, custom copy title, public opt-in and split names are isolated across sheet openings',async()=>{
  const {panel,state,files}=fixture('quark',2)
  const title='文件 1 等 2 项'
  assert.equal(panel.shareTitle,title)
  panel.text=''
  await panel.sendShare()
  assert.equal(state.writes.length,0)
  panel.shareAlternative=true
  panel.shareTitle='  假期\n合辑  '
  panel.chooseSharePeriod(3)
  assert.equal(panel.days,0)
  assert.match(panel.shareButtonLabel(),/免码/)
  await panel.sendShare()
  assert.deepEqual(state.writes[0],['merged',files,'',0,{access:'public',title:'假期 合辑'}])
  assert.equal(state.copies[0],'假期 合辑\nhttps://example.invalid/1')
  panel.finishSheet()
  panel.action('分享',files)
  assert.equal(panel.shareAlternative,false)
  assert.equal(panel.days,7)
  assert.equal(panel.shareTitle,title)
  panel.shareTitle='不应该出现在逐项分享'
  panel.separateShares=true
  await panel.sendShare()
  assert.deepEqual(state.writes.slice(1),files.map(file=>['timed',[file],'Ab12',7,{access:'private'}]))
  await panel.copyIndividual()
  assert.equal(state.copies[1],'文件 1\nhttps://example.invalid/2\n提取码：Ab12\n\n文件 2\nhttps://example.invalid/3\n提取码：Ab12')
})

test('the period selector and displayed choices match each provider without changing a pending request',()=>{
  for(const platform of ['baidu','quark','pan115','pikpak','xunlei','tianyi','c139']){
    const {panel}=fixture(platform,1)
    const end=platform==='tianyi'?2:3
    if(!['tianyi','c139'].includes(platform)){
      assert.deepEqual(panel.shareChoiceLabels(),platform==='baidu'?['自动生成','自定义']:
        ['pan115','xunlei'].includes(platform)?['自定义','网盘发码']:['加密','免码'])
    }
    panel.chooseSharePeriod(end+1)
    assert.equal(panel.days,7)
    panel.pending=true
    panel.chooseSharePeriod(end)
    assert.equal(panel.days,7)
    panel.pending=false
    panel.chooseSharePeriod(end)
    assert.equal(panel.days,0)
    assert.doesNotMatch(panel.shareButtonLabel(),/免码/)
  }
})

test('only the selected mode supplies a code, Baidu generates per link and Lanzou changes require explicit opt-in',async()=>{
  for(const [platform,access] of [['baidu','random'],['xunlei','server'],['pan115','server'],['pikpak','public']]) {
    const {panel,state,files}=fixture(platform,2)
    if(platform==='baidu') for(const file of [...files,...state.live]) file.id='/'+file.id
    panel.separateShares=true
    panel.shareAlternative=platform!=='baidu'
    panel.days=0
    await panel.sendShare()
    assert.deepEqual(state.writes,files.map(file=>['timed',[file],'',0,{access}]))
  }
  const {panel,state,files}=fixture('lanzou',2)
  panel.changeShareCode=true
  panel.text='x'
  await panel.sendShare()
  assert.equal(state.writes.length,0)
  panel.text='Travel2026'
  await panel.sendShare()
  assert.deepEqual(state.writes,files.map(file=>['web','0',file,'Travel2026',true]))
  assert.deepEqual(state.copies,[])
})

test('PikPak accepts exact 4–10 characters in the form, no public fallback on clearing',async()=>{
  const {panel,state}=fixture('pikpak',1)
  for(const bad of ['','abc','01234567890']){
    panel.text=bad
    await panel.sendShare()
  }
  assert.equal(state.writes.length,0)
  panel.text='sT12345678'
  panel.shareTitle='短片'
  await panel.sendShare()
  assert.equal(state.writes[0][2],panel.text)
  assert.equal(state.copies[0].split('\n')[0],'短片')
})

test('stopping interrupts only the isolated request, retains existing receipts and ignores a late response', async () => {
  for (const when of ['listing','issuing','dismissed']) {
    const {panel,state} = fixture()
    panel.separateShares = true
    const started = Promise.withResolvers(), delayed = Promise.withResolvers()
    const block = async () => { started.resolve(); await delayed.promise }
    if (when==='listing') state.onList = block
    else state.onSubmit = i=>i===2 ? block() : undefined
    const pending = panel.sendShare()
    await started.promise
    if (when==='dismissed') { panel.disposed=true; panel.closeSheet(); panel.finishSheet() }
    else panel.stopIndividual()
    assert.equal(state.closed,1)
    assert.equal(panel.pending,false)
    delayed.resolve()
    await pending
    await panel.sendShare()
    await panel.copyIndividual()
    assert.equal(state.writes.length,when==='listing'?0:2)
    if (when==='issuing') {
      assert.match(panel.shareReport.entries[1].issue,/未确认/)
      assert.deepEqual(state.copies,[receipt(1)])
    } else assert.deepEqual(state.copies,[])
  }
})

test('no requests for stale, malformed, unsupported or mixed selections, no writes after authority changes', async () => {
  for (const reason of ['tooMany','unsupported','directory','listing','duplicate','readonly','moved','space','grant',
    'duplicateId','badCode','before','after','copy','webSetting','parent','version']) {
    const platform = reason==='unsupported'?'wopan':reason==='space'?'ctfile':reason==='webSetting'?'lanzou':'quark'
    const {panel,state,files} = fixture(platform, reason==='tooMany'?101:3)
    panel.separateShares=true
    if (reason==='directory') state.live[0].space=true
    if (reason==='listing') state.onList=()=>{state.valid=false}
    if (reason==='duplicate') state.live.push({...state.live[0],folder:!state.live[0].folder})
    if (reason==='readonly') files[1].readOnly=true
    if (reason==='moved') state.live[0].name='changed'
    if (reason==='parent') { files[0].listedParent='a'; state.live[0].listedParent='b' }
    if (reason==='version') { files[0].listedVersion='a'; state.live[0].listedVersion='b' }
    if (reason==='space') state.space='17'
    if (reason==='grant') state.live[1].readOnly=true
    if (reason==='duplicateId') files[1].id=files[0].id
    if (reason==='badCode') panel.text='x'
    if (reason==='before') state.valid=false
    if (reason==='after') state.onSubmit=()=>{state.valid=false}
    if (reason==='webSetting') panel.changeShareCode=true
    await panel.sendShare()
    if (reason==='copy') state.valid=false
    await panel.copyIndividual()
    assert.equal(state.writes.length,reason==='copy'?3:reason==='after'?1:0,reason)
    assert.deepEqual(state.copies,[],reason)
  }
})

test('an ambiguous write is not replayed, an explicit rejection skips one file, expiry stops before re-login',async()=>{
  for (const reason of ['分享结果未确认','timeout https://fixture.invalid/private','登录已过期，请重新登录','不允许分享']) {
    const {panel,state}=fixture()
    panel.separateShares=true
    state.onSubmit=i=>{if(i===2)throw new Error(reason)}
    await panel.sendShare()
    await panel.sendShare()
    assert.equal(state.writes.length,reason==='不允许分享'?3:2)
    assert.equal(panel.pending,false)
    assert.doesNotMatch(JSON.stringify(panel.shareReport),/private/)
    assert.equal(state.redirects,0)
    await panel.copyIndividual()
    assert.equal(state.copies[0].split('\n\n').length,reason==='不允许分享'?2:1)
    panel.closeSheet()
    panel.finishSheet()
    assert.equal(state.redirects,reason.startsWith('登录')?1:0)
  }
})

test('Quark and UC re-open a separate Personal adapter and keep only matching public receipts in selection order',async()=>{
  const personal = ['../core/Links.ts','Files.ts','ContentLinks.ts','ShareCapabilities.ts','Personal.ets'].map(source).join('\n')
  const build = new Function('AccountStore','accountCookie','rcp',stripTypeScriptTypes(personal,{mode:'transform'}) + '\nreturn Personal')
  for (const platform of ['quark','uc']) {
    const requests = []
    const list = [1,2,3].map(i=>({fid:String(i),file_name:'demo'+i,dir:i===1,size:i*25}))
    const domain = platform==='quark'?'pan.quark.cn':'drive.uc.cn'
    const client = {
      Request:class {
        constructor(url,method,headers,body) {
          this.path=new URL(url).pathname
          this.body=body && JSON.parse(body)
        }
      },
      createSession:()=>({
        async fetch(req) {
          requests.push(req)
          const data = req.path.endsWith('/file/sort') ? {list} :
            req.path.endsWith('/share') ? {share_id:'task'+req.body.fid_list[0]} :
            {pwd_id:'public'+req.body.share_id.at(-1),passcode:req.body.share_id==='task2'?'wrong':'Ab12'}
          return {statusCode:200,toString:()=>JSON.stringify({status:200,data})}
        },
        close(){},cancel(){}
      })
    }
    const Personal = build({watching:()=>()=>true},async()=> 'sample',client)
    const {panel,state} = fixture(platform)
    panel.finishSheet()
    panel.account = new Personal(platform,undefined,'sample')
    panel.action('分享',(await panel.account.list('0')).reverse())
    panel.separateShares=true
    await panel.sendShare()
    await panel.sendShare()
    await panel.copyIndividual()
    assert.deepEqual(state.copies,['demo3\nhttps://'+domain+'/s/public3\n提取码：Ab12'])
    assert.deepEqual(requests.filter(row=>row.body?.fid_list).map(row=>row.body.fid_list),[['3'],['2']])
    assert.deepEqual(requests.filter(row=>row.body?.share_id).map(row=>row.body.share_id),['task3','task2'])
    assert.match(panel.shareReport.entries[1].issue,/未确认/)
    assert.equal((await panel.account.list('0')).length,3)
  }
})

test('copy during a pending share uses only the receipts known at the tap and does not release the write lock', async()=>{
  const {panel,state} = fixture()
  panel.separateShares=true
  const second = Promise.withResolvers(), blocked = Promise.withResolvers()
  state.onSubmit=async i=>{if(i===2){second.resolve();await blocked.promise}}
  const pending=panel.sendShare()
  await second.promise
  await panel.copyIndividual()
  await panel.copyIndividual(1)
  assert.deepEqual(state.copies,[receipt(1)])
  assert.ok(panel.pending)
  blocked.resolve()
  await pending
  await panel.copyIndividual()
  assert.equal(state.copies[1],[1,2,3].map(receipt).join('\n\n'))
})

test('a repeated service URL cannot be attributed to a different folder or file',async()=>{
  const {panel,state}=fixture()
  panel.separateShares=true
  state.duplicate=true
  await panel.sendShare()
  await panel.copyIndividual()
  assert.equal(state.writes.length,2)
  assert.match(panel.shareReport.entries[1].issue,/未确认/)
  assert.deepEqual(state.copies,[receipt(1)])
})
