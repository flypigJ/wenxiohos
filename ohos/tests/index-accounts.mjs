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
const source = [read('cloud/AccountGroups.ts'), read('cloud/DriveLayout.ts'),
  'class Index {', ...methods, '}'].join('\n').replace(/^import .+$/gm, '').replace(/^export /gm, '')
const load = new Function('providers', 'DriveLogin', 'nativeManagement', 'displaySize',
  stripTypeScriptTypes(source, {mode:'transform'}) + '\nreturn {Index,DriveStatus,Presence}')
const flush = () => new Promise(resolve => setImmediate(resolve))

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
