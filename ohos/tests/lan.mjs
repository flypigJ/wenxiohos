import assert from 'node:assert/strict'
import { test } from 'node:test'
import { privateIp, sameLan, readRequest, headerEnd, safeUploadName, MAX_FILE, MAX_HEADER }
  from '../entry/src/main/ets/lan/LanProtocol.ts'

const host = '192.168.16.4:42120'
const sender = '192.168.16.7'
const fields = 'Host: ' + host + '\r\nX-Wenxi: test-token'
const text = 'POST /text HTTP/1.1\r\n' + fields + '\r\nContent-Length: 6'

test('Accept only peers on the same private IPv4 subnet', () => {
  for (const address of ['10.0.0.1', '172.16.0.4', '172.31.254.1', sender]) {
    assert.ok(privateIp(address))
  }
  for (const address of ['172.32.0.7', '127.0.0.1', '169.254.1.1', '10.0.1.256', '10.0.01.1', '::1']) {
    assert.equal(privateIp(address), false)
  }
  assert.ok(sameLan('192.168.16.4', sender, 29))
  assert.equal(sameLan('192.168.16.8', sender, 29), false)
  assert.equal(sameLan('192.168.17.1', sender, 24), false)
  assert.equal(sameLan('203.0.113.5', '203.0.113.4', 24), false)
})

test('Find a split HTTP header without consuming the binary payload', () => {
  const data = Buffer.concat([Buffer.from(text + '\r\n\r\n'), Buffer.from('文字')])
  for (let split = text.length; split < text.length + 4; split++) {
    assert.equal(headerEnd(data.subarray(0, split), 0), -1)
    assert.equal(headerEnd(data, split), text.length)
  }
  assert.equal(headerEnd(Buffer.from('x'.repeat(MAX_HEADER) + '\r\n\r\n'), 0), -1)
  assert.deepEqual(readRequest(text, host), {
    method: 'POST', path: '/text', token: 'test-token', length: 6
  })
  assert.equal(readRequest(text + '\r\nOrigin: http://' + host, host).method, 'POST')
})

test('Reject conflicting headers, unexpected origins and oversized requests', () => {
  for (const request of [
    text.replace(host, 'unrelated.invalid'),
    text + '\r\nOrigin: https://unrelated.invalid',
    text + '\r\nContent-Length: 6',
    text + '\r\nTransfer-Encoding: chunked',
    text.replace('POST', 'GET'),
    text.replace('Length: 6', 'Length: -1'),
    text.replace('Length: 6', 'Length: ' + (MAX_FILE + 1)),
    text.replace('POST', 'DELETE')
  ]) assert.throws(() => readRequest(request, host))
})

test('Reject path components, reserved names, control characters and invalid escapes', () => {
  assert.equal(safeUploadName(encodeURIComponent('示例 #1.txt')), '示例 #1.txt')
  for (const value of ['.', '..', '  ', '%2Ffoo', '..%5Cfoo', 'a%00b', 'a%0db', '%xx', '字'.repeat(70)]) {
    assert.throws(() => safeUploadName(value))
  }
})
