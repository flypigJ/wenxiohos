import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const src = ['DirectoryTrail.ets', 'DirectoryRows.ets'].map(n =>
  readFileSync(new URL('../entry/src/main/ets/cloud/' + n, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
let now = 200000
const { DirectoryTrail, DirectoryRows } = new Function('Date', stripTypeScriptTypes(src, {mode:'transform'}) +
  '\nreturn { DirectoryTrail, DirectoryRows }')({now: () => now})
const dir = id => ({ folder: true, name: id, id })
const grant = () => ({ calls: 0, cancel() { this.calls++ } })
const good = () => true

test('breadcrumb jump restores that parent and offset, disposing intervening grants exactly once', () => {
  const h = new DirectoryTrail()
  const a = grant(), b = grant(), c = grant()
  const root = [dir('A'), dir('B')]
  h.remember([], root, 120, a, good)
  h.remember([dir('A')], [dir('B')], 55, b, good)
  h.remember([dir('A'),dir('B')], [dir('C')], 27, c, good)
  root.splice(0)
  const snapshot = h.take([])
  assert.equal(snapshot.offset, 120)
  assert.deepEqual(snapshot.rows, [dir('A'),dir('B')])
  assert.equal(snapshot.session, a)
  assert.equal(h.take([]), undefined)
  h.clear()
  assert.deepEqual([a.calls,b.calls,c.calls], [0,1,1])
})

test('back cache rejects another path, account, stale grants and invalidated ancestors', () => {
  const h = new DirectoryTrail()
  const a = grant(), b = grant(), c = grant(), d = grant()
  h.remember([dir('A')], [], 1, a, good)
  assert.equal(h.take([dir('B')]), undefined)
  let same = true
  h.remember([], [dir('private')], 0, b, () => same)
  same = false
  assert.equal(h.take([]), undefined)
  h.remember([], [], 0, c, good)
  now += 90000
  assert.equal(h.take([]), undefined)
  h.remember([], [], 0, d, good)
  h.clear()
  assert.equal(h.take([]), undefined)
  assert.deepEqual([a.calls,b.calls,c.calls,d.calls], [1,1,1,1])
})

test('deep navigation and very large folders keep a bounded in-memory back stack', () => {
  const h = new DirectoryTrail()
  const grants = Array.from({ length: 10 }, grant)
  const path = []
  for (let i = 0; i < 10; i++) {
    h.remember(path, [dir(String(i))], i, grants[i], good)
    path.push(dir(String(i)))
  }
  assert.deepEqual(grants.map(g => g.calls), [1,1,0,0,0,0,0,0,0,0])
  h.remember(path, Array(10001).fill(dir('big')), 0, undefined, good)
  assert.equal(h.take(path), undefined)
  assert.ok(grants.every(g => g.calls === 1))
})

test('lazy list refresh swaps the target of an unchanged row and detaches a removed listener', () => {
  const rows = new DirectoryRows()
  let calls = 0
  const listener = { onDataReloaded() { calls++ } }
  rows.registerDataChangeListener(listener)
  rows.registerDataChangeListener(listener)
  rows.replace([{ ...dir('same'), grant: 'old' }])
  const first = rows.key(0)
  rows.replace([{ ...dir('same'), grant: 'new' }])
  assert.equal(calls, 2)
  assert.equal(rows.totalCount(), 1)
  assert.equal(rows.getData(0).grant, 'new')
  assert.notEqual(first, rows.key(0))
  assert.ok(!rows.key(0).includes('new'))
  rows.unregisterDataChangeListener(listener)
  rows.replace([])
  assert.equal(calls, 2)
  assert.equal(rows.totalCount(), 0)
})
