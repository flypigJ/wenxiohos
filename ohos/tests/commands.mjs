import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const src = ['core/Providers.ts', 'core/Links.ts', 'cloud/Commands.ets'].map(f =>
  readFileSync(new URL('../entry/src/main/ets/' + f, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const build = new Function('rcp', stripTypeScriptTypes(src, { mode: 'transform' }) +
  '\nreturn { mobileCommand, ThunderCommand, thunderLink, parseLinks }')
const { mobileCommand, parseLinks, thunderLink } = build({})

test('Mobile cloud parses symbolic and nine-character commands entirely offline', () => {
  const [l] = parseLinks(mobileCommand('中国移动云盘 /*a+b&c:/ 提取码为【A4bc】'))
  assert.equal(l.platform, 'c139')
  assert.equal(new URL(l.url).searchParams.get('linkCode'), 'a+b&c')
  assert.equal(l.code, 'A4bc')
  const [cn] = parseLinks(mobileCommand('「一二三四五六七八九」 7Cde'))
  assert.equal(new URL(cn.url).searchParams.get('linkCode'), '一二三四五六七八九')
  assert.equal(cn.code, '7Cde')
  const [punctuation] = parseLinks(mobileCommand("/*A+B'#%.):/"))
  assert.equal(new URL(punctuation.url).searchParams.get('linkCode'), "A+B'#%.)")
  assert.throws(() => mobileCommand('/*a:/ /*b:/'))
  assert.throws(() => mobileCommand('one two'))
  assert.throws(() => mobileCommand('x'.repeat(2001)))
})

function location(url) {
  return JSON.stringify({ ext: { kouling_type: 'share_page' }, location: url })
}

test('Thunder validates the returned origin and drops navigation and tracking parameters', () => {
  assert.equal(thunderLink(location('http://pan.xunlei.com/s/TEST-1?ref=ref&pwd=Gd90')), 'https://pan.xunlei.com/s/TEST-1?pwd=Gd90')
  assert.equal(thunderLink(location('https://example.com/r?url=https://pan.xunlei.com/s/X')), '')
  assert.equal(thunderLink(location('https://pan.xunlei.com.evil.example/s/X')), '')
  assert.equal(thunderLink('{}'), '')
})

test('Thunder tries normalized and original forms, never follows redirects, and respects cancellation', async () => {
  const inputs = []
  const rcp = {
    Request: class {
      constructor(url) { this.url = new URL(url) }
    },
    createSession(config) {
      assert.equal(config.requestConfiguration.transfer.autoRedirect, false)
      return {
        async fetch(req) {
          assert.equal(req.url.origin, 'https://api-shoulei-ssl.xunlei.com')
          inputs.push(req.url.searchParams.get('wd'))
          return { statusCode: 200, toString: () => inputs.length === 1 ? '{}' : location('https://pan.xunlei.com/s/ABC') }
        },
        close() {}
      }
    }
  }
  const task = new (build(rcp).ThunderCommand)()
  assert.equal(await task.resolve('「文本+?」'), 'https://pan.xunlei.com/s/ABC')
  task.cancel()
  await assert.rejects(task.resolve('again'), /已取消/)
  assert.deepEqual(inputs, ['文本+', '「文本+?」'])
})
