// Native command history flow against real in-memory SQL, with no account,
// network, pasteboard or filesystem writes.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { DatabaseSync } from 'node:sqlite'
import { test } from 'node:test'

const read = name => readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
const tick = () => new Promise(resolve => setImmediate(resolve))
const body = (file, methods) => {
  const source = read(file)
  return methods.split(' ').map(name => {
    const start = source.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
    assert.ok(start >= 0, name)
    return source.slice(start, source.indexOf('\n  }', start) + 4)
  }).join('\n')
}
const code = ['core/Providers.ts','core/Links.ts','core/Library.ets','cloud/QuarkCommand.ets',
  'cloud/Commands.ets','core/CommandHistory.ets'].map(read)
code.push('class Index {', body('pages/Index.ets', 'fill copy stopCommand resolveLocal resolvedCommand resolveThunder ' +
  'shareOpened open go saved inputCurrent receive clearRecent reuseCommand eraseCommands changeHistory clearAccounts librarySheetLimit'), '}',
  'class CommandHistoryPanel {',body('core/CommandHistoryPanel.ets','load current confirmRemoval bodyLimit'),'}',
  'class CloudPanel {',body('cloud/CloudPanel.ets','load'),'}')
const moduleSource = stripTypeScriptTypes(code.join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, ''),
  { mode:'transform' }) + '\nreturn {Index, CloudPanel, CommandHistory, ParsedCommand, parseLinks, Library, ThunderCommand, CommandHistoryPanel}'

const quark = 'https://pan.quark.cn/s/alpha'
const uc = 'https://drive.uc.cn/s/beta'
const thunder = 'https://pan.xunlei.com/s/share?pwd=1234'
const mobile = '/*口令:/ 提取码：Q123'

function setup(t) {
  const sql = new DatabaseSync(':memory:')
  t.after(() => sql.close())
  const s = {preferences:new Map(), opened:0, valid:true, toast:[], calls:[]}
  const db = {
    executeSql: statement => sql.exec(statement),
    executeSync(statement, args = []) {
      if (s.failTrim && statement.includes('NOT IN')) throw new Error('disk')
      if (s.failDelete && statement.startsWith('DELETE FROM commands WHERE id =')) throw new Error('disk')
      sql.prepare(statement).run(...args)
    },
    async querySql(statement) {
      const rows = sql.prepare(statement).all().map(Object.values)
      if (s.queryGate) await s.queryGate
      let i = -1
      return {goToNextRow:()=>++i < rows.length, getString:n=>rows[i][n], getLong:n=>rows[i][n], close() {}}
    },
    beginTransaction: () => sql.exec('BEGIN'), rollBack: () => sql.exec('ROLLBACK'), commit: () => sql.exec('COMMIT')
  }
  const relationalStore = {SecurityLevel:{S4:4}, async getRdbStore(_,config) {
    assert.deepEqual(config, {name:'wenxi_commands.db', securityLevel:4, encrypt:true, allowRebuild:false})
    s.opened++
    if (s.openGate) await s.openGate
    return db
  }}
  const prefs = {getPreferencesSync:() => ({
    getSync:(k,v) => s.preferences.get(k) ?? v, putSync:(k,v) => s.preferences.set(k,v),
    hasSync:k => s.preferences.has(k), deleteSync:k => s.preferences.delete(k),
    flushSync() {if (s.failPrefs) {s.failPrefs=false; throw new Error('preferences')}}, flush() {}
  })}
  const env = {
    relationalStore, preferences:prefs, $r:x=>x, canList:()=>true, touchFeedback() {}, changeDirection:()=>0,
    pasteboard:{ShareOption:{LOCALDEVICE:1},
      createData:(_,text)=>({text,getProperty(){return {}},setProperty(p){this.properties=p}}),
      getSystemPasteboard:()=>({setData:data=>{s.clipboard=data}})},
    AccountStore:{watching:()=>()=>s.valid, clear:async()=>{}}, UploadQueue:{forgetCopies(){}},
    webview:{WebCookieManager:{clearAllCookiesSync(){}},WebStorage:{deleteAllData(){}}},
    ShareSession: class {
      async list(){if(s.failList)throw new Error('failure'); return []}
      usesAccount(){return true}
      cancel(){}
    }
  }
  const m = new Function(...Object.keys(env),moduleSource)(...Object.values(env))
  m.ThunderCommand.prototype.resolve = async text => {s.calls.push(text); if(s.thunderGate)await s.thunderGate; return thunder}
  const routes = []
  const view = Object.assign(new m.Index(), {
    routes:{size:()=>routes.length,getAllPathName:()=>routes,pushPathByName:name=>routes.push(name),clear:()=>{routes.length=0}},
    raw:'', page:'', tab:0, resolving:false, openRevision:0, parseRevision:0, history:[], favorites:[],
    remember:true, library:new m.Library({}), context:()=>({}), toast:msg=>s.toast.push(msg), quotas:new Map(),
    loginState:{reset(){}}, makeGroups(){}, getUIContext:()=>({showAlertDialog:options=>{s.dialog=options}})
  })
  const panel = Object.assign(new m.CloudPanel(), {
    stack:[], stopSearch(){},setDirection(){},onShareOpened:(link,count)=>view.shareOpened(link,count)
  })
  const link = url => m.parseLinks(url)[0]
  const capture = (text, dest = link(quark)) => new m.ParsedCommand(dest.platform, text, dest, m.CommandHistory.revision())
  return Object.assign(s, m, {view,panel,link,capture,list:()=>m.CommandHistory.list({}),
    save:(text,dest=link(quark),count=0)=>m.CommandHistory.record({},capture(text,dest),dest,count)})
}

test('exact provider + original text updates one stable id, reorders and trims to 300 atomically', async t => {
  const s = setup(t)
  const original = "  口令' \n"
  await s.save(original)
  const first = (await s.list())[0]
  await s.save(original, s.link(uc))
  await s.save(original.trim())
  await s.save(original, s.link(quark + '2?pwd=Q123'), 7)
  const rows = await s.list()
  assert.deepEqual(rows.map(row => [row.platform,row.text]),
    [['quark',original],['quark',original.trim()],['uc',original]])
  assert.equal(rows[0].id, first.id)
  assert.deepEqual([rows[0].url,rows[0].code,rows[0].count],[quark + '2','Q123',7])
  s.failTrim = true
  await assert.rejects(s.save(original))
  assert.deepEqual(await s.list(),rows)
  s.failTrim = false
  await s.CommandHistory.clear({},first.id)
  assert.deepEqual(await s.list(),rows.slice(1))
  for(let i=0;i<301;i++) await s.save('command ' + i)
  const recent = await s.list()
  assert.deepEqual([recent.length,recent[0].text,recent.at(-1).text],[300,'command 300','command 1'])
  assert.equal(s.opened,1)
  assert.equal(s.preferences.size,0)
})

test('only explicit supported commands and a successful current root listing can save', async t => {
  const s = setup(t)
  const {view,panel} = s
  const text = '分享链接 ' + quark + '\n提取码：2a4b'
  view.received = text
  view.receive()
  assert.equal(s.opened,0)
  view.resolveLocal('quark', text)
  await view.open(view.links[0])
  assert.equal(s.opened,0)
  assert.equal(s.preferences.size,0)
  panel.link = view.selected
  s.failList = true
  await panel.load([])
  s.failList = false
  s.valid = false
  await panel.load([])
  s.valid = true
  panel.link = s.link(quark + 'wrong')
  await panel.load([])
  panel.link = view.selected
  await panel.load([{id:'child'}])
  assert.equal(s.opened,0)
  await panel.load([])
  await tick()
  const [item] = await s.list()
  assert.deepEqual([item.text,item.url,item.code,item.count],[text,quark,'2a4b',0])
  view.shareOpened(panel.link,8)
  assert.deepEqual(await s.list(),[item])
  assert.equal(s.preferences.size,0)
})

test('original text can be reused without automatically sending or writing it', async t => {
  const s = setup(t)
  const {view} = s
  for (const [platform,text] of [['uc','链接 ' + uc],['xunlei','「口令」'],['c139',mobile]]) {
    view.fill(text)
    if (platform === 'xunlei') await view.resolveThunder(text)
    else view.resolveLocal(platform,text)
    assert.equal(view.links[0].platform,platform)
    await view.open(view.links[0])
    view.shareOpened(view.selected,3)
    await tick()
    const item = (await s.list())[0]
    assert.equal(item.text,text)
    if(platform === 'c139') assert.equal(item.code,'Q123')
    view.fill('')
    view.commandSheet = true
    const before = s.calls.length
    view.reuseCommand(item)
    assert.equal(view.raw,text)
    assert.equal(view.reusedPlatform,platform)
    assert.deepEqual(view.links,[])
    assert.equal(s.calls.length,before)
    assert.equal(s.clipboard,undefined)
  }
  assert.deepEqual(s.calls,['「口令」'])
  assert.equal((await s.list()).length,3)
  assert.equal(s.preferences.size,0)
})

test('history sheets leave a scrollable body beneath the close button in short and tall windows', t => {
  const s=setup(t)
  const sheet=new s.CommandHistoryPanel()
  Object.assign(s.view,{edgeTop:24,edgeBottom:12})
  for (const height of [180,328,780,1600]) {
    s.view.screenHeight=height
    sheet.limit=s.view.librarySheetLimit()
    assert.equal(sheet.bodyLimit()+96,sheet.limit)
    assert.ok(sheet.bodyLimit()>=84)
  }
})

test('history sheet confirms deletion, preserves rows on storage failure and copies only on demand', async t => {
  const s = setup(t)
  const sheet = Object.assign(new s.CommandHistoryPanel(), {active:true,context:()=>({}),getUIContext:()=>({
    showAlertDialog:options=>{s.dialog=options},getPromptAction:()=>({showToast:message=>s.toast.push(message)})
  })})
  await s.save('one')
  await s.save('two')
  await sheet.load()
  const first = sheet.items[0]
  sheet.confirmRemoval(first)
  s.dialog.primaryButton.action()
  assert.deepEqual(sheet.items,await s.list())
  s.failDelete=true
  sheet.confirmRemoval(first)
  await s.dialog.secondaryButton.action()
  assert.deepEqual(sheet.items,await s.list())
  assert.equal(sheet.items.length,2)
  s.failDelete=false
  sheet.confirmRemoval(first)
  await s.dialog.secondaryButton.action()
  assert.deepEqual(sheet.items.map(row=>row.text),['one'])
  assert.equal(sheet.current(first),false)
  assert.equal(s.clipboard,undefined)
  assert.equal(await s.view.copy(sheet.items[0].text,true),true)
  assert.equal(s.clipboard.text,'one')
  assert.equal(s.clipboard.properties.shareOption,1)
  sheet.confirmRemoval()
  await s.dialog.secondaryButton.action()
  assert.deepEqual(await s.list(),[])
})

test('open, pending reads and late cloud completions cannot restore cleared records', async t => {
  const s = setup(t)
  let release
  s.openGate = new Promise(done=>{release=done})
  const pending = s.save('first')
  const cleared = s.CommandHistory.clear({})
  const latest = s.save('second')
  release()
  await Promise.all([pending,cleared,latest])
  assert.deepEqual((await s.list()).map(row=>row.text),['second'])
  s.queryGate = new Promise(done=>{release=done})
  const read = s.list()
  await tick()
  const token = s.capture('late')
  await s.CommandHistory.clear({})
  release()
  assert.deepEqual(await read,[])
  await s.CommandHistory.record({},token,s.link(quark),8)
  assert.deepEqual(await s.list(),[])
  s.thunderGate = new Promise(done=>{release=done})
  s.view.fill('口令')
  const request = s.view.resolveThunder('口令')
  await s.view.eraseCommands()
  release()
  await request
  assert.deepEqual(s.view.links,[])
  assert.deepEqual(await s.list(),[])
})

test('invalid addresses, unsupported providers, mismatched shares and favorite-only passcodes are excluded', async t => {
  const s = setup(t)
  for (const text of [' ','a'.repeat(2001),'\x00']) await s.save(text)
  for (const dest of ['https://pan.baidu.com/s/a',quark + '?redirect=other',quark + '/other']) {
    await s.save('command',s.link(dest))
  }
  const command = s.capture('valid')
  await s.CommandHistory.record({},command,s.link(uc),3)
  await s.CommandHistory.record({},command,s.link(quark+'2'),3)
  await s.CommandHistory.record({},command,s.link(quark),-1)
  assert.equal(s.opened,0)
  await s.CommandHistory.record({},command,{...s.link(quark),code:'Q123'},0)
  assert.equal((await s.list())[0].code,'')
})

test('history switch, clear-all and account erasure cover commands independently of public history', async t => {
  const s = setup(t)
  const {view} = s
  await s.save('valid')
  view.clearRecent()
  s.dialog.primaryButton.action()
  assert.equal((await s.list()).length,1)
  view.clearRecent()
  s.dialog.secondaryButton.action()
  await tick()
  assert.deepEqual(await s.list(),[])
  await s.save('old')
  s.failPrefs = true
  view.changeHistory(false)
  assert.equal(view.remember,true)
  assert.equal((await s.list()).length,1)
  view.changeHistory(false)
  await tick()
  assert.deepEqual(await s.list(),[])
  assert.deepEqual([...s.preferences.entries()],[['history','[]'],['remember',false]])
  view.fill(mobile)
  view.resolveLocal('c139',mobile)
  await view.open(view.links[0])
  view.shareOpened(view.selected,5)
  await tick()
  assert.deepEqual(await s.list(),[])
  view.changeHistory(true)
  await s.save('new')
  view.clearAccounts()
  await s.dialog.secondaryButton.action()
  assert.deepEqual(await s.list(),[])
})
