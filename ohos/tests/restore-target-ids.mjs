// Only a provider's explicit copy result can authorize automatic cleanup.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { driveFixture, loadDrive } from './support/drive.mjs'

const { DriveV1, Guangya } = loadDrive(['drives/DriveV1.ts', 'drives/Guangya.ts'], ['DriveV1', 'Guangya'])
const request = (platform, ids = ['42']) => ({
  platform, shareId: 'share', code: '', token: 'share-token', parent: '0', ancestors: [],
  items: ids.map(id => ({ id, name: id + '.txt', folder: false, bytes: 4, download: '' })),
  details: ids.map(id => ({ id, folder: false, s3: 'node-1' }))
})

test('Xunlei confirms only distinct destination IDs from the complete trace or single-file receipt', async () => {
  const restore = (reply, ids) => driveFixture(DriveV1, 'xunlei', [reply]).drive.restore(request('xunlei', ids), '7')
  const trace = json => ({ params: { trace_file_ids: json } })
  assert.deepEqual(await restore(trace('{"42":"copied"}')), ['copied'])
  assert.deepEqual(await restore({ file_id: 'copied' }), ['copied'])
  for (const bad of [{ file_id: '42' }, { file_id: '7' }, { file_id: Number.MAX_SAFE_INTEGER + 1 },
    trace('{"42":"42"}'), trace('{"42":"7"}'), trace('{"42":"first","42":"last"}')]) {
    await assert.rejects(restore(bad))
  }
  await assert.rejects(restore(trace('{"42":"43","43":"44"}'), ['42', '43']))
})

test('PikPak task completion and Guangya acknowledgement never identify the resulting file', async () => {
  const pp = driveFixture(DriveV1, 'pikpak', [
    { restore_task_id: 'job' }, { phase: 'PHASE_TYPE_COMPLETE', id: 'job', file_id: '42' }
  ])
  assert.deepEqual(await pp.drive.restore(request('pikpak'), '7'), [])
  for (const replies of [[{ code: 0, data: {} }], [
    { taskId: 'job' }, { taskId: 'job', status: 2, detail: { code: 0, fileId: 42 } }
  ]]) {
    const duck = driveFixture(Guangya, 'guangya', replies)
    assert.deepEqual(await duck.drive.restore(request('guangya'), '7'), [])
  }
})

// Match cloud_audit_test.dart's mshare submission followed by a task poll.
async function panRestore(receipt, ids = ['42']) {
  const { Pan123, RestoreTransport } = loadDrive(['drives/RestoreTransport.ets', 'drives/Pan123.ets'],
    ['Pan123', 'RestoreTransport'])
  const { drive } = driveFixture(Pan123, 'pan123', [])
  let submissions = 0
  RestoreTransport.prototype.check = () => {}
  RestoreTransport.prototype.pan = async (_node, _uuid, body) =>
    body ? { taskID: 'task-' + (++submissions) } : { status: 2, ...receipt }
  return drive.restore(request('pan123', ids), '7')
}

test('123 only newFileId identifies the new file, generic IDs still signal completion', async () => {
  assert.deepEqual(await panRestore({ newFileId: 43 }), ['43'])
  assert.deepEqual(await panRestore({ newFileId: '43', FileId: 43 }), ['43'])
  for (const result of [{}, { FileId: 42 }, { fileId: 43 }]) {
    assert.deepEqual(await panRestore(result), [''])
  }
  await assert.rejects(panRestore({ newFileId: 42 }))
  await assert.rejects(panRestore({ newFileId: '7' }))
  await assert.rejects(panRestore({ newFileId: 43 }, ['42', '43']))
})
