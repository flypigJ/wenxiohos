import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

// Use the actual page's grouping and quota publication methods. Each provider
// completes independently, in the order chosen below.
const read = file => readFileSync(new URL('../entry/src/main/ets/' + file, import.meta.url), 'utf8')
const page = read('pages/Index.ets')
const methods = ['makeGroups', 'refreshAccounts', 'noteLogin', 'setCapacity', 'usageText'].map(name => {
  const start = page.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(start >= 0, name)
  return page.slice(start, page.indexOf('\n  }', start) + 4)
})
const jobs = 'const TemporaryCopies = { schedule() {} }; const UploadQueue = { refreshCopies() {} };'
const source = [jobs, read('cloud/AccountGroups.ts'), read('cloud/DriveLayout.ts'),
  'class Index {', ...methods, '}'].join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const load = new Function('providers', 'DriveLogin', 'nativeManagement', 'displaySize',
  stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn {Index,DriveStatus,Presence}')
const flush = () => new Promise(resolve => setImmediate(resolve))

// Keep the sheet's own event handlers and the page's real bindings. In
// particular, an account write can finish after the dismiss animation.
function pickerFixture() {
  const picker = read('cloud/AccountPicker.ets')
  const extract = (text, names) => names.map(name => {
    const head = text.search(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'))
    assert.ok(head >= 0, name)
    return text.slice(head, text.indexOf('\n  }', head) + 4)
  }).join('\n')
  const pageCode = extract(page, ['accounts', 'chooseAccount', 'accountChooser', 'onBackPress', 'noteLogin'])
  const sheetCode = extract(picker, ['select', 'relogin', 'forget', 'refresh', 'current', 'close'])
  const disappear = page.slice(page.indexOf('dragBar: true, onDisappear:', page.indexOf('.bindSheet($$this.accountSheet')))
  const dismiss = disappear.slice(disappear.indexOf('=> {') + 3, disappear.indexOf('} })') + 1)
  const finish = picker.match(/aboutToDisappear\(\): void \{[^\n]+/)[0]
  const code = jobs + 'class Page {\n' + pageCode + '\ndismiss() ' + dismiss + '\n}\nclass Sheet {\n' +
    finish + '\n' + sheetCode + '\n}'
  let callbacks, release
  const waiting = new Promise(resolve => { release = resolve })
  const state = { nav: [], selected: [], haptics: 0, statuses: { quark: 'active', baidu: 'active' } }
  const { Page, Sheet } = new Function('AccountStore', 'AccountPicker', 'Presence', 'touchFeedback', 'nativeManagement',
    stripTypeScriptTypes(code, {mode:'transform'}) + ';return {Page, Sheet}')(
    {select: (_,id) => { state.selected.push(id); return waiting }, forget: () => waiting, list: async () => [],
      canRelogin: (_,id) => id==='A'}, args => { callbacks = args },
    { Check: 'check', Off: 'off', Active: 'active' }, () => state.haptics++, () => true)
  const view = Object.assign(new Page(), {
    accountRound: 0, page: '', tab: 1, routes: { size: () => 0 }, makeGroups() {},
    loginState: { update: (id, status) => { state.statuses[id] = status } },
    quotas: new Map([['quark', 10], ['baidu', 50]]), drive: (p, manage, add, id) =>
      state.nav.push(id ? [p.id, manage, add, id] : [p.id, manage, add])
  })
  const open = id => {
    view.accounts({id, label: id})
    view.accountChooser()
    return Object.assign(new Sheet(), callbacks, { working: false, closed: false,
      getUIContext: () => ({ showAlertDialog: options => { state.dialog = options } }) })
  }
  return { view, open, state, release }
}

test('logout completing after a sheet change updates only the original provider and keeps the new quota', async () => {
  const {view, open, state, release} = pickerFixture()
  const first = open('quark')
  const pending = first.forget({ id: 'A', selected: true })
  first.close()
  first.aboutToDisappear()
  view.dismiss()
  open('baidu')
  release()
  await pending
  assert.deepEqual(state.statuses, { quark: 'off', baidu: 'active' })
  assert.deepEqual([...view.quotas], [['baidu', 50]])
  assert.equal(state.haptics, 0)
  assert.equal(view.accountSheet, true)
})

test('dismissing while selecting cannot reopen an account or consume a newer sheet', async () => {
  for (const mode of ['close', 'back', 'reopen']) {
    const {view, open, state, release} = pickerFixture()
    const first = open('quark')
    const pending = first.select({ id: 'A', selected: false })
    if (mode === 'back') assert.equal(view.onBackPress(), true)
    else if (mode === 'reopen') view.accountSheet = false // swipe dismiss, before aboutToDisappear
    else first.close()
    assert.equal(view.accountSheet, false)
    assert.equal(view.tab, 1)
    if (mode === 'reopen') open('quark')
    release()
    await pending
    view.dismiss()
    assert.deepEqual(state.nav, [])
    assert.equal(state.haptics, 0)
    assert.equal(view.accountSheet, mode === 'reopen')
  }
})

test('normal selection and adding still navigate only once after the account sheet closes', async () => {
  for (const add of [false, true]) {
    const {view, open, state, release} = pickerFixture()
    const sheet = open('quark')
    release()
    if (add) sheet.onAdd(sheet.round)
    else await sheet.select({ id: 'A', selected: false })
    assert.equal(view.accountSheet, false)
    assert.deepEqual(state.nav, [])
    view.dismiss()
    view.dismiss()
    assert.deepEqual(state.nav, [['quark', true, add]])
  }
})

test('re-login and expired account taps carry only the chosen local ID and never preselect it', async () => {
  for (const expired of [true,false]) {
    const {view,open,state,release}=pickerFixture()
    const sheet=open('quark')
    const row={id:'A',title:'Work',selected:false,expired}
    release()
    if (expired) await sheet.select(row)
    else sheet.relogin(row)
    assert.deepEqual(state.selected,[])
    assert.deepEqual(state.nav,[])
    assert.equal(state.statuses.quark,'active')
    assert.equal(view.quotas.get('quark'),10)
    view.dismiss()
    view.dismiss()
    assert.deepEqual(state.nav,[['quark',true,true,'A']])
  }
})

test('an unverifiable profile offers a separate login only after confirmation and ignores stale dialog actions',()=>{
  for(const stale of [false,true]) {
    const {view,open,state}=pickerFixture()
    const sheet=open('quark')
    sheet.relogin({id:'web',selected:true})
    assert.ok(state.dialog)
    assert.equal(view.accountSheet,true)
    assert.deepEqual(state.nav,[])
    if(stale) { sheet.close(); open('baidu') }
    state.dialog.secondaryButton.action()
    view.dismiss()
    assert.deepEqual(state.nav,stale?[]:[['quark',true,true]])
    assert.deepEqual(state.selected,[])
  }
})

function fixture() {
  const providers = ['quark','uc','baidu'].map(id => ({id,label:id}))
  const calls = []
  const login = {presence(id, last, quota, force) {
    return new Promise((resolve,reject) => calls.push({id,last,force,reject,
      done(status, used) {
        if (used !== undefined) quota(id, used, 100)
        resolve(status)
      }
    }))
  }}
  const {Index, DriveStatus, Presence} = load(providers, login, () => true, String)
  const view = Object.assign(new Index(), {
    loginState: new DriveStatus(), quotas: new Map(), tab: 1, page: '', filter: '', managing: false,
    layout: {order:['uc','baidu','quark'], hidden:['baidu']}
  })
  view.makeGroups()
  const active = () => view.driveGroups.find(group => group.title === Presence.Active)?.rows.map(p => p.id) ?? []
  return {view, calls, active, ...Presence}
}

test('a fast drive displays its quota before a slow drive returns, preserving current order and visibility', async () => {
  const {view,calls,active,Active} = fixture()
  const scan = view.refreshAccounts()
  assert.deepEqual(calls.map(c => c.id), ['uc','quark'])
  calls[1].done(Active, 17)
  await flush()
  assert.deepEqual(active(), ['quark'])
  assert.equal(view.usageText('quark'), '17 / 100')
  view.noteLogin('quark', Active)
  calls[0].done(Active, 33)
  await scan
  assert.deepEqual(active(), ['uc','quark'])
  assert.equal(view.usageText('uc'), '33 / 100')
  view.managing = true
  view.makeGroups()
  assert.equal(view.driveGroups.flatMap(g => g.rows).length, 3)
})

test('a switch invalidates only that drive, including its late quota and status', async () => {
  const {view,calls,active,Active,Check} = fixture()
  const scan = view.refreshAccounts()
  view.noteLogin('quark', Check)
  calls[1].done(Active, 90)
  calls[0].done(Active, 11)
  await scan
  assert.equal(view.quotas.has('quark'), false)
  assert.equal(view.loginState.state('quark'), Check)
  assert.deepEqual(active(), ['uc'])
  assert.equal(view.usageText('uc'), '11 / 100')
})

test('reset clears the entire scan and delayed results cannot repopulate cleared quotas', async () => {
  const {view,calls,active,Active} = fixture()
  const scan = view.refreshAccounts()
  view.loginState.reset()
  view.quotas.clear()
  view.makeGroups()
  for (const call of calls) call.done(Active, 66)
  await scan
  assert.deepEqual(active(), [])
  assert.equal(view.quotas.size, 0)
})

test('pull to refresh supersedes an older automatic scan, including stale failures', async () => {
  const {view,calls,active,Active,Off} = fixture()
  view.noteLogin('quark', Active)
  const auto = view.refreshAccounts()
  const pull = view.refreshAccounts(true)
  assert.deepEqual(calls.map(c => c.force), [false,false,true,true])
  calls[2].done(Off)
  calls[3].done(Active, 45)
  await pull
  calls[0].done(Active, 70)
  calls[1].reject(new Error('offline'))
  await auto
  assert.equal(view.quotas.has('uc'), false)
  assert.deepEqual(active(), ['quark'])
  assert.equal(view.usageText('quark'), '45 / 100')
})

test('a picker above a live directory can pin the sheet until an account mutation has finished',async()=>{
  for(const operation of ['select','forget']){
    const {view,open,release}=pickerFixture()
    const sheet=open('quark')
    const working=[]
    sheet.onWorking=(round,busy)=>working.push([round,busy])
    const result=sheet[operation]({id:'A',selected:operation==='forget'})
    sheet.close()
    assert.equal(view.accountSheet,true)
    assert.deepEqual(working,[[sheet.round,true]])
    release()
    await result
    assert.deepEqual(working,[[sheet.round,true],[sheet.round,false]])
    if(operation==='forget')sheet.close()
    assert.equal(view.accountSheet,false)
  }
})
