import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const src = readFileSync(new URL('../entry/src/main/ets/cloud/copy/CopyDestination.ets', import.meta.url), 'utf8')
const model = src.split('  build() {')[0].replace(/^import .+$/gm, '')
  .replace(/@Component\s+export struct CopyDestination/, 'class CopyDestination').replaceAll('@State ', '') + '}'
const build = new Function('AccountStore', 'DriveLogin', 'providers', 'UploadQueue',
  stripTypeScriptTypes(model, { mode: 'transform' }) + '\nreturn CopyDestination')

const space = id => ({ space: true, folder: true, spaceId: id, id: '@ctfile:' + id })
const next = () => new Promise(resolve => setImmediate(resolve))

async function mounted(platform = 'ctfile') {
  const s = { source: true, target: true, bound: true, opened: [], large: false }
  const store = {
    ownerId: () => 'source', watching: p => () => p === platform ? s.target : s.source,
    copyRows: () => [{ id: 'target', selected: true }],
    bindCopy: (platform, ownerId) => ({ platform, ownerId, valid: () => s.bound })
  }
  const login = { async open() {
    const owner = {
      async connect(_quota, id) { this.space = id ?? '1'; await s.wait },
      uploadSpace() { return this.space },
      close() { this.closed = true }
    }
    s.opened.push(owner)
    return owner
  } }
  const Picker = build(store, login, [{ id: platform }], { supports: () => true })
  const picker = Object.assign(new Picker(), {
    platform: 'quark', onBackReady(fn) { s.back = fn },
    onBrowse(large) { s.large = large },
    getUIContext: () => ({ getPromptAction: () => ({ showToast() {} }) })
  })
  picker.aboutToAppear()
  await picker.choose(picker.entries[0])
  if (platform === 'ctfile') await picker.selectSpace(space('2'))
  return Object.assign(s, { picker })
}

test('CTFile copy goes up a directory, then to spaces, recipients and finally the source', async () => {
  const s = await mounted()
  const { picker, back, opened } = s
  assert.equal(s.large, true)
  let depth = 1
  picker.visit.back(() => depth-- > 0)
  assert.equal(back(), true)
  assert.equal(picker.choosingSpace, false)
  assert.equal(s.large, true)
  assert.equal(back(), true)
  assert.equal(picker.choosingSpace, true)
  assert.equal(s.large, false)
  assert.equal(picker.owner, opened[0])
  assert.equal(picker.back, undefined)
  await picker.selectSpace(space('3'))
  assert.equal(picker.owner.uploadSpace(), '3')
  assert.equal(s.large, true)
  assert.equal(back(), true)
  assert.equal(picker.choosingSpace, true)
  assert.equal(back(), true)
  assert.equal(picker.browsing, false)
  assert.equal(s.large, false)
  assert.equal(opened[0].closed, true)
  assert.equal(back(), false)
})

test('invalidated CTFile bindings and ordinary drives return directly to recipients', async () => {
  for (const expired of ['bound', 'source', 'target', 'ordinary']) {
    const s = await mounted(expired === 'ordinary' ? 'uc' : 'ctfile')
    assert.equal(s.large, true)
    s[expired] = false
    assert.equal(s.back(), true)
    assert.equal(s.picker.browsing, false)
    assert.equal(s.large, false)
    assert.equal(s.opened[0].closed, true)
    assert.equal(s.opened.length, 1)
    assert.equal(s.back(), false)
  }
})

test('late CTFile callbacks from another space cannot submit, reset or steal the new back action', async () => {
  const { picker, back } = await mounted()
  const first = picker.visit
  const sent = []
  picker.submit = async id => { sent.push(id) }
  const pending = first.verify(picker.owner)
  assert.equal(back(), true)
  await assert.rejects(pending, /account/)
  const spaces = picker.visit
  spaces.select(space('3'))
  await next()
  const second = picker.visit
  assert.equal(picker.owner.uploadSpace(), '3')
  let handled = 0
  second.back(() => { handled++; return true })
  first.error(new Error('account'))
  first.close()
  spaces.close()
  first.back(() => false)
  await first.commit('0')
  await assert.rejects(first.verify(picker.owner), /account/)
  assert.equal(picker.visit, second)
  assert.equal(back(), true)
  assert.equal(handled, 1)
  await second.commit('0')
  assert.deepEqual(sent, ['0'])
  picker.aboutToDisappear()
  await second.commit('0')
  assert.equal(back(), false)
  assert.deepEqual(sent, ['0'])
})

test('back during root verification retires the old reader and a cancelled reopen cannot replace a later account', async () => {
  const s = await mounted()
  const { picker, back, opened } = s
  opened[0].space = ''
  let release
  s.wait = new Promise(resolve => { release = resolve })
  assert.equal(back(), true)
  await next()
  assert.equal(opened[0].closed, true)
  assert.ok(picker.opening)
  assert.equal(back(), true)
  s.wait = undefined
  await picker.choose(picker.entries[0])
  release()
  await next()
  assert.equal(opened[1].closed, true)
  assert.equal(picker.owner, opened[2])
  assert.equal(picker.choosingSpace, true)
  assert.equal(picker.opening, '')
})

test('a revoked target during a space change cannot leave the old workspace selectable', async () => {
  const s = await mounted()
  assert.equal(s.back(), true)
  let release
  s.wait = new Promise(resolve => { release = resolve })
  const switching = s.picker.selectSpace(space('3'))
  assert.equal(s.back(), true)
  assert.equal(s.picker.submitting, true)
  s.bound = false
  release()
  await switching
  assert.equal(s.opened[0].closed, true)
  assert.equal(s.picker.visit, undefined)
  assert.equal(s.picker.browsing, false)
  assert.equal(s.picker.submitting, false)
})
