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
const rcp = {
  Request: class {
    constructor(url, method, headers, content) { Object.assign(this, { url, method, headers, content }) }
  },
  createSession() {
    return {
      async fetch(request) { calls.push(request); return { statusCode: 204 } },
      close() {}
    }
  }
}
`
const compiled = adapter + stripTypeScriptTypes(body)
const { makeAccount, childOf, parentOf, readDirectory, DavClient, calls } =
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
