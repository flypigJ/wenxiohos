// Test the production admission promises only. No requests, buffers or files.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = readFileSync(new URL('../entry/src/main/ets/transfers/RangePool.ets', import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const load = new Function(stripTypeScriptTypes(source, { mode: 'transform' }) + '\nreturn Slots')
const small = 128 * 1024
const large = 2 * small
const tick = () => new Promise(resolve => setImmediate(resolve))

test('a waiting 256 KiB request gets the next two released 128 KiB slots despite continuous small work', async () => {
  const slots = load()
  const a = { limit: () => 512 }, b = { limit: () => 512 }, fast = { limit: () => 64 }
  await Promise.all(Array.from({ length: 512 }, (_, i) => slots.take(i % 2 ? a : b, small, i)))
  const starts = []
  const requests = [
    slots.take(fast, large, 0).then(() => starts.push('fast')),
    slots.take(a, small, 512).then(() => starts.push('A')),
    slots.take(b, small, 513).then(() => starts.push('B'))
  ]
  slots.release(a, small)
  await tick()
  assert.deepEqual(starts, [])
  slots.release(b, small)
  await tick()
  assert.deepEqual(starts, ['fast'])
  slots.release(fast, large)
  await Promise.all(requests)
  assert.deepEqual(starts, ['fast', 'A', 'B'])
})

test('a capped owner does not reserve memory and cancelling a waiting owner wakes its successor', async () => {
  const slots = load()
  const capped = { limit: () => 1 }, other = { limit: () => 512 }, third = { limit: () => 1 }
  await slots.take(capped, small, 0)
  await Promise.all(Array.from({ length: 511 }, (_, i) => slots.take(other, small, i)))
  const blocked = assert.rejects(slots.take(capped, large, 1), /cancelled/)
  const cancelled = assert.rejects(slots.take(third, large, 0), /cancelled/)
  let admitted = false
  const next = slots.take(other, small, 512).then(() => { admitted = true })
  slots.release(other, small)
  await tick()
  assert.equal(admitted, false)
  slots.cancel(third)
  await tick()
  assert.equal(admitted, true)
  slots.cancel(capped)
  await Promise.all([blocked, cancelled, next])
})

test('seeking swaps only one owner’s offsets, reserving the bytes needed by the selected offset', async () => {
  const slots = load()
  const active = { limit: () => 512 }, video = { limit: () => 2 }, other = { limit: () => 1 }
  await Promise.all(Array.from({ length: 512 }, (_, i) => slots.take(active, small, i)))
  const starts = []
  const requests = [
    slots.take(video, small, 0).then(() => starts.push('video')),
    slots.take(other, small, 0).then(() => starts.push('other')),
    slots.take(video, large, small).then(() => starts.push('seek'))
  ]
  video.needed = () => [small]
  slots.release(active, small)
  await tick()
  assert.deepEqual(starts, [])
  slots.release(active, small)
  await tick()
  assert.deepEqual(starts, ['seek'])
  slots.release(video, large)
  await Promise.all(requests)
  assert.deepEqual(starts, ['seek', 'other', 'video'])
})

test('tiny requests still share the global 512 connection limit', async () => {
  const slots = load()
  const first = { limit: () => 512 }, next = { limit: () => 1 }
  await Promise.all(Array.from({ length: 512 }, (_, i) => slots.take(first, 1, i)))
  let admitted = false
  const pending = slots.take(next, 1, 0).then(() => { admitted = true })
  await tick()
  assert.equal(admitted, false)
  slots.release(first, 1)
  await pending
  assert.equal(admitted, true)
})
