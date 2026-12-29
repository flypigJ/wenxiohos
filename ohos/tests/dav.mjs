// Exercise the actual client against a small in-memory adapter for HarmonyOS APIs.
// XML token fixtures keep these tests offline and do not replace testing XmlPullParser on a device.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'

const source = readFileSync(new URL('../entry/src/main/ets/dav/DavClient.ets', import.meta.url), 'utf8')
const body = source.slice(source.indexOf('export interface DavItem'))
const adapter = `
const url = { URL: { parseURL: (path, base) => new URL(path, base) } }
const util = {
  generateRandomUUID(){ return "fixture" },
  TextEncoder: class { encodeInto(text) { return Buffer.from(text) } },
  Base64Helper: class { encodeToStringSync(bytes) { return bytes.toString('base64') } }
}
const xml = {
  EventType: { START_TAG: 0, END_TAG: 1, TEXT: 2 },
  XmlPullParser: class {
    constructor(events) { this.events = events }
    parseXml(options) {
      for (const [type, value] of this.events) {
        options.tokenValueCallbackFunction(type, { getName: () => value, getText: () => value })
      }
    }
  }
}
export const calls = []
export const memory = new Map()
const fs = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4, READ_ONLY: 8 },
  async open(path, mode) {
    if (mode & 1) memory.set(path, Buffer.alloc(0))
    return {fd:path}
  },
  writeSync(fd, data) {
    memory.set(fd, Buffer.concat([memory.get(fd), Buffer.from(data)]))
    return data.byteLength
  },
  statSync(fd) { return {size: memory.get(fd).length} },
  async close() {},
  async unlink(path) { memory.delete(path) }
}
const rcp = {
  UploadFromFile: class { constructor(file){this.data = memory.get(file.fd)} },
  Request: class {
    constructor(url, method, headers, content) { Object.assign(this, { url, method, headers, content }) }
  },
  createSession() {
    return {
      cancel() {},
      async fetch(request) {
        calls.push(request)
        if (request.method === 'GET') {
          request.destination(new Uint8Array([0, 1]).buffer)
          request.destination(new Uint8Array([2, 3]).buffer)
          return { statusCode: 200 }
        }
        if (request.method === 'PUT') request.configuration.tracing.httpEventsHandler.onUploadProgress(4,4)
        return { statusCode: 204 }
      },
      close() {}
    }
  }
}
`
const compiled = adapter + stripTypeScriptTypes(body)
const { makeAccount, childOf, parentOf, readDirectory, DavClient, DavCopy, calls, memory, COPY_LIMIT } =
  await import('data:text/javascript;base64,' + Buffer.from(compiled).toString('base64'))
const base = 'https://host/dav/'
const account = makeAccount('https://HOST/dav', 'ann', 'pass')

test('Normalize the WebDAV root and reject cleartext, user info, query strings and escaped separators', () => {
  assert.deepEqual(account, { base, user: 'ann', auth: 'Basic YW5uOnBhc3M=' })
  assert.equal(makeAccount('https://example.org:233/dav/公共 ', '', '').base,
    'https://example.org:233/dav/%E5%85%AC%E5%85%B1/')
  for (const bad of ['http://host', 'https://foo:bar@host/dav', 'https://host/?f=x',
    'https://host/#hash', 'https://host/bad%2fpath']) {
    assert.throws(() => makeAccount(bad, '', ''))
  }
})

test('Only directly contained entries under the same HTTPS origin are actionable', () => {
  const child = path => childOf(base, path, false, 0, '')
  for (const path of [base, '/dav', '/dav/', '/dav/some/sub', '/dav/%2e%2e/secret',
    '/dav/%2f', '/dav/test?query', 'https://bad.host/dav/v', 'https://x@y/dav/a', '/dav/%00',
    '//d/dav/xx', '/dav/file#name', 'https://host:444/dav/test', '/dav/a%5cb']) {
    assert.equal(child(path), undefined, path)
  }
  assert.equal(child('/dav/a%20b%23').name, 'a b#')
  assert.equal(child('raw%26name').name, 'raw&name')
  assert.equal(parentOf(base, base + 'dir/child/'), base + 'dir/')
  assert.equal(parentOf(base, base), base)
  assert.equal(parentOf(base, base + 'dir/'), base)
})

test('Parse DAV multistatus events, ignore self, duplicates and denied files, and sort folders first', () => {
  const entry = (path, properties = []) => [[0, 'D:response'], [0, 'D:href'], [2, path],
    [1, 'D:href'], ...properties, [1, 'D:response']]
  const events = [
    [0, 'D:multistatus'], ...entry('/dav/'),
    ...entry('/dav/test%26%20name.mp3', [[0, 'D:getcontentlength'], [2, '256'], [1, 'D:getcontentlength']]),
    ...entry('/dav/test%26%20name.mp3'),
    ...entry('https://host/dav/%E5%AD%90', [[0, 'D:collection'], [1, 'D:collection']]),
    ...entry('/dav/forbidden', [[0, 'D:status'], [2, 'HTTP/1.1 404 Not Found'], [1, 'D:status']]),
    ...entry('https://other.example/dav/f'), ...entry('/dav/dir/child'), [1, 'D:multistatus']
  ]
  assert.deepEqual(readDirectory(base, events), [
    { name: '子', href: base + '%E5%AD%90/', directory: true, size: -1, modified: '' },
    { name: 'test& name.mp3', href: base + 'test%26%20name.mp3', directory: false, size: 256, modified: '' }
  ])
  assert.throws(() => readDirectory(base, [[0, 'html'], [1, 'html']]))
})

test('Create, move and delete use the appropriate verbs and never follow redirects', async () => {
  const client = new DavClient(account)
  const item = childOf(base, '/dav/test/', true, -1, '')
  await client.mkdir(base, 'new folder')
  await client.move(item, base, 'next')
  await client.remove(item)
  assert.deepEqual(calls.map(r => r.method), ['MKCOL', 'MOVE', 'DELETE'])
  assert.equal(calls[0].url, base + 'new%20folder/')
  assert.equal(calls[1].headers.destination, base + 'next/')
  assert.equal(calls[1].headers.overwrite, 'F')
  for (const call of calls) {
    assert.equal(call.configuration.transfer.autoRedirect, false)
    assert.equal(call.headers.authorization, account.auth)
  }
  await assert.rejects(client.move(item, item.href, 'child'))
  await assert.rejects(client.remove({ ...item, href: base }))
  await assert.rejects(client.move(item, 'https://different.example/dir/', 'item'))
  assert.equal(calls.length, 3)
})

const remote = makeAccount('https://remote.example/dav/', 'other', 'pw')
const original = childOf(base, '/dav/from.txt', false, 4, '')

test('Same account uses a server-side COPY with no overwrite and no intermediate file', async () => {
  const job = new DavCopy()
  calls.length = 0
  await job.copy(account, original, account, base, 'moved.txt', '/cache', () => {})
  assert.equal(calls.length, 1)
  assert.equal(calls[0].method, 'COPY')
  assert.equal(calls[0].headers.destination, base + 'moved.txt')
  assert.equal(calls[0].headers.overwrite, 'F')
  assert.equal(memory.size, 0)
  await assert.rejects(job.copy(account, original, account, base, original.name, '/cache', () => {}))
  await assert.rejects(job.copy(account, original, account, 'https://other.example/dav/', 'copy', '/cache', () => {}))
})

test('Inter-server GET and PUT use separate credentials, transfer identical bytes and clear the cache', async () => {
  const job = new DavCopy()
  calls.length = 0
  const progress = []
  await job.copy(account, original, remote, remote.base, 'copy', '/cache', step => progress.push(step))
  assert.deepEqual(calls.map(r => r.method), ['GET', 'PUT'])
  assert.equal(calls[0].headers.authorization, account.auth)
  assert.equal(calls[1].headers.authorization, remote.auth)
  assert.notEqual(calls[0].headers.authorization, calls[1].headers.authorization)
  assert.ok(calls.every(r => r.configuration.transfer.autoRedirect === false))
  assert.equal(calls[1].headers['if-none-match'], '*')
  assert.equal(calls[1].url, remote.base + 'copy')
  assert.deepEqual(calls[1].content.data, Buffer.from([0, 1, 2, 3]))
  assert.match(progress.at(-1), /100%/)
  assert.equal(memory.size, 0)
})

test('An invalid length, size mismatch or cancellation prevents PUT and removes temporary data', async () => {
  for (const size of [COPY_LIMIT + 1, -1, 3, 5, 4]) {
    calls.length = 0
    const job = new DavCopy()
    await assert.rejects(job.copy(account, { ...original, size }, remote, remote.base, 'copy', '/cache', step => {
      if (size === 4 && step.includes('50%')) job.cancel()
    }))
    if (size < 0 || size > COPY_LIMIT) assert.equal(calls.length, 0)
    assert.ok(calls.every(r => r.method !== 'PUT'))
    assert.equal(memory.size, 0)
  }
})
