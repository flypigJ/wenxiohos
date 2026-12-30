import assert from 'node:assert/strict'
import test from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const code = ['core/Providers.ts','core/Links.ts','search/Lookup.ts'].map(file =>
  readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const { readSources, githubSource, queryFor, filterHits, hits, originOK } = new Function(
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {readSources,githubSource,queryFor,filterHits,hits,originOK}')()

const base = {
  key: 'demo', name: '示例站点', kind: 'disk', baseUrl: 'https://lookup.example.org',
  search: {
    request: { path: '/s?q=${keyword}&page=${page}' },
    response: { type: 'json' }, list: { path: 'data.items' },
    map: { title: { path: 'file.0.title', transform: 'stripTags' }, detailUrl: { path: 'link' },
      pass: { path: 'password' }, otherInfo: { path: 'provider' } }
  }
}

test('Source import validates origins, drops request headers and never interprets untrusted regex', () => {
  for (const key of ['http://example.org', 'https://127.0.0.1', 'https://local', 'https://me@example.org',
    'https://example.org/path', 'https://intranet.local', 'https://[::1]', 'https://router.lan']) {
    assert.equal(originOK(key), false)
  }
  assert.ok(originOK('https://public.example.org:8443'))
  const copy = structuredClone(base)
  copy.search.request.headers = { Authorization: 'never-save-this' }
  copy.detail = { executor: 'unused' }
  const list = readSources(JSON.stringify({ rules: [copy, copy, null, { ...base, key: 'invalid', baseUrl: 'file:///' }] }))
  assert.equal(list.length, 1)
  assert.doesNotMatch(JSON.stringify(list), /never-save-this|unused/)
  copy.search.request.path = '//other.example.org'
  assert.equal(readSources(JSON.stringify(copy)).length, 0)
  copy.search.request.path = '/search'
  copy.search.map.title.regex = '(a+)+$'
  assert.equal(readSources(JSON.stringify(copy)).length, 0)
})

test('GET and JSON POST templates escape keywords without adding fields or second-pass interpretation', () => {
  assert.equal(queryFor(base, '墨 & 火', 2).url,
    'https://lookup.example.org/s?q=' + encodeURIComponent('墨 & 火') + '&page=2')
  const post = structuredClone(base)
  post.search.request = { path: '/search', method: 'POST', body: { type: 'json',
    data: { term: '${keywordRaw}', opts: { page: '${page}' } } } }
  const term = 'A"\\\n,"override":true\n${page}'
  assert.deepEqual(JSON.parse(queryFor(post, term, 7).data), { term, opts: { page: '7' } })
})

test('Nested JSON extraction strips markup, filters terms and de-duplicates identical links', () => {
  const file = { file: [{ title: '<em>示例</em> 课件' }], link: 'https://disk.example.org/s/abc', password: 'Ab12', provider: 'PDF' }
  const rows = hits(base, JSON.stringify({ data: { items: [file, file, { ...file, link: 'javascript:xxx' }] } }))
  assert.deepEqual(rows, [{ title: '示例 课件', link: file.link, pass: 'Ab12', info: 'PDF', origin: base.name }])
  assert.equal(filterHits(rows, '示例 pdf', '', 'disk.example.org').length, 1)
  assert.equal(filterHits(rows, '课件', '杂志 pdf', '').length, 0)
  assert.equal(filterHits(rows, '', '', 'no.example.org').length, 0)
})

test('HTML child/descendant match resolves relative paths and preserves escaped URL parameters', () => {
  const rule = structuredClone(base)
  rule.search.response.type = 'html'
  rule.search.list = { selector: '.list > div' }
  rule.search.map = { title: { selector: 'h4 a' },
    detailUrl: { selector: 'a', pick: 'attr', attr: 'href', prefix: '${baseUrl}/' },
    otherInfo: { selector: 'p.note' } }
  const rows = hits(rule, '<section class="list"><div><h4><a href="/s/one?a=1&amp;b=2"><em>墨</em>水</a></h4>' +
    '<p class="note">1 MB</p></div><div><h4><a href="s/two">试卷</a></h4></div></section>')
  assert.equal(rows.length, 2)
  assert.equal(rows[0].title, '墨水')
  assert.equal(rows[0].link, rule.baseUrl + '/s/one?a=1&b=2')
  assert.equal(rows[0].info, '1 MB')
  assert.equal(rows[1].link, rule.baseUrl + '/s/two')
})

test('Magnet mapping preserves tracker data, rejects invalid hashes and supports list element attributes', () => {
  const rule = structuredClone(base)
  rule.kind = 'magnet'
  const hash = '0123456789abcdef0123456789abcdef01234567'
  const magnet = 'magnet:?xt=urn:btih:' + hash
  const file = { file: [{ title: 'Public sample' }], link: magnet + '&dn=Demo' }
  const rows = hits(rule, JSON.stringify({ data: { items: [file, { ...file, link: 'magnet:?xt=urn:btih:123' }] } }))
  assert.equal(rows.length, 1)
  assert.equal(rows[0].link, file.link)
  rule.search.response.type = 'html'
  rule.search.list = { selector: 'ul.files' }
  rule.search.map = { title: { selector: 'a' }, detailUrl: { pick: 'attr', attr: 'id', prefix: 'magnet:?xt=urn:btih:' } }
  assert.equal(hits(rule, '<ul class="files" id="' + hash + '"><a>Sample</a></ul>')[0].link, magnet)
})

test('Built-in GitHub search maps public repository URLs and ignores missing descriptions', () => {
  const rows = hits(githubSource(), JSON.stringify({ items: [{
    full_name: 'example/demo', html_url: 'https://github.com/example/demo', description: null
  }] }))
  assert.equal(rows[0].title, 'example/demo')
  assert.equal(rows[0].info, '')
})
