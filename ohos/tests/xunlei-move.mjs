import assert from 'node:assert/strict'
import { test } from 'node:test'
import { driveFixture, loadDrive } from './support/drive.mjs'

const { DriveV1 } = loadDrive(['drives/DriveV1.ts'], ['DriveV1'])
const items = [{ id: 'file', folder: false }, { id: 'sub', folder: true }]
const file = { id: 'file', name: 'demo.mp4', kind: 'drive#file' }
const dir = { id: 'sub', name: 'sub', kind: 'drive#folder' }

test('Xunlei moves once, then confirms every selected kind and ID within one complete target listing', async () => {
  const { drive, calls } = driveFixture(DriveV1, 'xunlei', [
    {}, { files: [file] }, { files: [dir] }, { files: [dir, { ...file, kind: 'drive#folder' }] },
    { files: [file], next_page_token: 'A+1' }, { files: [dir] }
  ])
  await drive.change(items, 'target')
  assert.equal(calls.length, 6)
  assert.equal(calls[0].method, 'POST')
  assert.deepEqual(calls[0].payload.to, { parent_id: 'target', space: '' })
  assert.ok(calls.slice(1).every(call => call.method === 'GET' && call.params.get('parent_id') === 'target'))
  assert.equal(calls.at(-1).params.get('page_token'), 'A+1')
})

test('Xunlei delayed or invisible root move stops after eight reads and never retries the write', async () => {
  const { drive, calls } = driveFixture(DriveV1, 'xunlei', [{}, ...Array(8).fill({ files: [dir] })])
  await assert.rejects(drive.change(items, '0'), /已受理移动.*刷新确认/)
  assert.equal(calls.length, 9)
  assert.ok(calls.slice(1).every(call => call.method === 'GET' && call.params.get('parent_id') === ''))
})

test('Xunlei refusal, account expiry and cancellation stop the move confirmation', async () => {
  for (const [reply, count, message] of [
    [[{ success: false }], 1, /拒绝/],
    [[{}, { error: 'unauthenticated' }], 2, /登录已过期/],
    [[{}, { files: [] }, new Error('账号已变更')], 3, /账号已变更/]
  ]) {
    const { drive, calls } = driveFixture(DriveV1, 'xunlei', reply)
    await assert.rejects(drive.change(items, 'target'), message)
    assert.equal(calls.length, count)
  }
})
