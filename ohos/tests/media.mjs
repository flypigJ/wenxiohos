// Run with Node 24. Tests use local input and make no media or network calls.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { parseCaptions, captionAt, extension, mimeOf, clock, audioDisplayTitle } from '../entry/src/main/ets/media/MediaFormat.ts'
import { receiverURL, parseDevice, xmlEscape, localHost } from '../entry/src/main/ets/media/CastProtocol.ts'

test('Identify by display name first and ignore URL signatures and fragments', () => {
  assert.equal(mimeOf(extension('音乐 #01.M4A', 'https://example.test/v1/file')), 'audio/mp4')
  assert.equal(extension('第 2 集？#2.mkv', ''), 'mkv')
  assert.equal(extension('https://example.test/v1/movie.MP4?item=1.srt', ''), 'mp4')
  assert.equal(mimeOf(extension('文档.PDF', 'https://example.test/path/file.zip')), 'application/pdf')
  assert.equal(mimeOf(extension('文件', 'https://example.test/a.JPG?a=b.pdf#c.mp4')), 'image/jpeg')
  assert.equal(extension('无后缀', 'https://example.test/folder.md/data?a=x.txt'), '')
  assert.equal(mimeOf(extension('音频', 'file://docs/music/sample.FLAC')), 'audio/flac')
  assert.equal(mimeOf(extension('', 'https://example.test/movie.M3U8?a=3')), 'application/vnd.apple.mpegurl')
  assert.equal(mimeOf('unknown'), 'application/octet-stream')
})

test('Audio display keeps the track name without exposing a path or a signed source', () => {
  assert.equal(audioDisplayTitle('现场录音 #01?.M4A'), '现场录音 #01?')
  assert.equal(audioDisplayTitle('原声.第一辑.flac'), '原声.第一辑')
  assert.equal(audioDisplayTitle('录音.2026'), '录音.2026')
  assert.equal(audioDisplayTitle('https://example.test/signed.mp3?signature=private'), '音频文件')
  assert.equal(audioDisplayTitle('file://docs/example.wav'), '音频文件')
  assert.equal(audioDisplayTitle(''), '音频文件')
})

test('Display elapsed time without wrapping long videos', () => {
  assert.equal(clock(-5), '00:00')
  assert.equal(clock(59999), '00:59')
  assert.equal(clock(3722000), '1:02:02')
  assert.equal(clock(25 * 3600000), '25:00:00')
})

test('Read mixed WebVTT and SRT cues and handle seeking backwards', () => {
  const cues = parseCaptions('WEBVTT\n\n00:02.000 --> 00:03.120 align:start\n你好\n\n' +
    '1\r\n00:00:00,500 --> 00:00:01,000\r\n<i>one</i>\r\ntwo\r\n\r\n')
  assert.deepEqual(cues, [
    { start: 500, end: 1000, text: 'one\ntwo' },
    { start: 2000, end: 3120, text: '你好' }
  ])
  assert.equal(captionAt(cues, 500), 'one\ntwo')
  assert.equal(captionAt(cues, 1000), '')
  assert.equal(captionAt(cues, 2200), '你好')
  assert.equal(captionAt(cues, 3120), '')
  assert.equal(captionAt(cues, 499), '')
})

test('Ignore invalid, reversed and empty subtitle intervals', () => {
  const data = '00:03.00 --> 00:01.00\nreverse\n\n00:61.0 --> 01:02.0\nbad\n\n00:02.0 --> 00:03.0\n\n'
  assert.deepEqual(parseCaptions(data), [])
  assert.equal(captionAt([], 12), '')
})

const host = '192.168.0.2'
const desc = 'http://192.168.0.2:8999/dir/media.xml'
const service = 'urn:schemas-upnp-org:service:AVTransport:1'
const sample = '<root><friendlyName>Living &amp; dining</friendlyName><service><serviceType>' +
  service + '</serviceType><controlURL>cast</controlURL></service></root>'

test('Resolve SSDP descriptors only on the responding private IPv4 host', () => {
  for (const allowed of ['10.0.0.1', '172.16.1.3', '172.31.255.3', host]) assert.ok(localHost(allowed))
  for (const address of ['127.0.0.1', '169.254.169.254', '192.168.1.345', '172.32.1.2', '10.0.00.2']) {
    assert.equal(localHost(address), false)
  }
  assert.ok(receiverURL(desc, host))
  for (const url of ['http://192.168.0.2@external.test/', 'http://192.168.0.2\\example.test',
    'http://192.168.0.2:66000', 'http://192.168.0.2:0', 'http://192.168.0.3/x', 'http://example.test']) {
    assert.equal(receiverURL(url, host), false)
  }
})

test('Parse only AVTransport endpoints and confine all control requests to the responder', () => {
  assert.deepEqual(parseDevice(sample, desc, host), {
    name: 'Living & dining', host, service, control: 'http://192.168.0.2:8999/dir/cast'
  })
  assert.equal(parseDevice(sample.replace('cast', '/play'), desc, host).control, 'http://192.168.0.2:8999/play')
  assert.equal(parseDevice(sample.replace('AVTransport', 'RenderingControl'), desc, host), undefined)
  for (const endpoint of ['http://192.168.0.3/control', 'https://example.test/play', '//example.test/play']) {
    assert.equal(parseDevice(sample.replace('cast', endpoint), desc, host), undefined)
  }
  assert.equal(xmlEscape('a&b><'), 'a&amp;b&gt;&lt;')
})
