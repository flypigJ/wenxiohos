import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['core/Providers.ts', 'core/Links.ts', 'cloud/QuarkCommand.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
    .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
const { resolve, hint } = new Function(stripTypeScriptTypes(source, { mode: 'transform' }) +
  '\nreturn { resolve: localCloudCommand, hint: localCommandHint }')()

function deep(platform, value) {
  const quark = platform === 'quark'
  const payload = quark ? { params: { query: value } } : { additionProps: value }
  return platform + '://share?' + (quark ? 'qk_params' : 'clouddrive_params') + '=' + encodeURIComponent(JSON.stringify(payload))
}

for (const [platform, host] of [['quark', 'pan.quark.cn'], ['uc', 'drive.uc.cn']]) {
  const other = platform === 'quark' ? 'uc' : 'quark'
  const id = 'Case_A-92'
  const url = 'https://' + host + '/s/' + id
  test(platform + ' recognizes one explicit official share in copied text, keeping its code out of the URL', () => {
    for (const text of ['链接：' + url + '?pwd=Ab12&way=kouling。',
      '访问码为【Ab12】\n' + host + '/s/' + id,
      '「' + url + '」\n提取码：Ab12\n复制后打开网盘',
      '链接:' + url + '?way=kouling&passcode=Ab12 提取码 Ab12']) {
      const link = resolve(platform, text)
      assert.equal(link.url, url)
      assert.equal(link.platform, platform)
      assert.equal(link.name, id)
      assert.equal(link.code, 'Ab12')
    }
    assert.equal(resolve(platform, url).code, '')
    for (const prefix of ['账号密码：myPassword', 'user_pwd=Ab12', '提取码 http', '密码：Passw0rd']) {
      assert.equal(resolve(platform, prefix + '\n' + url).code, '')
    }
  })

  test(platform + ' decodes the upstream deep link exactly once and reconstructs only an HTTPS share', () => {
    for (const passcode of ['A%2B+B', 'D83A', '', undefined]) {
      const raw = deep(platform, { pwd_id: id, passcode, ignored: 'secret-must-not-leak' })
      const link = resolve(platform, '分享文件「' + raw + '」')
      assert.equal(link.url, url)
      assert.equal(link.code, passcode ?? '')
      assert.doesNotMatch(JSON.stringify(link), /secret|params|Props/)
      assert.throws(() => resolve(other, raw))
      assert.throws(() => resolve(platform, raw + '&redirect=other'))
    }
  })

  test(platform + ' rejects foreign, ambiguous, nested, stale or unsafe targets without echoing the input', () => {
    const valid = deep(platform, { pwd_id: id })
    for (const text of [url + ' ' + url, url + ' ' + valid, url + '?pwd=a123 提取码：b456',
      url + '?pwd=a123&password=other', url + '?token=secret', url + '#/list', url + '/../other',
      'https://example.test/?url=' + url, 'javascript:' + url, url.replace(host, host + '.example'),
      url.replace(host, host + '@example.test'), url.replace(host, 'user@' + host),
      url.replace(host, host + ':443'), url.replace('https:', 'http:'), 'https://' + host + '/list',
      valid.replace('://share?', '://other?'), valid.replace('://share?', '://share@evil.test?'),
      valid.replace('%7B', '%257B'), valid.replace('%7B', '%7G'),
      deep(platform, { pwd_id: '../other' }), deep(platform, { pwd_id: 12 }),
      deep(platform, { pwd_id: id, passcode: 1234 }), deep(platform, { pwd_id: id, passcode: 'x'.repeat(129) }),
      deep(platform, { pwd_id: id, passcode: 'Ab12\nCookie=secret' }), deep(platform, { pwd_id: 'x'.repeat(129) })]) {
      assert.throws(() => resolve(platform, text), error => !/secret|https|Case_A|example|Cookie/.test(error.message))
    }
    assert.throws(() => resolve(other, url))
    assert.throws(() => resolve('other', url))
    assert.throws(() => resolve(platform, ' '.repeat(2001) + url))
  })
}

test('opaque Quark and UC commands are never guessed or substituted with a login', () => {
  for (const [platform, text] of [['quark', '/~example~:/'], ['quark', '咐置示例叩苓'],
    ['uc', '~U_Cexample~'], ['uc', '觸示例就緒']]) {
    assert.throws(() => resolve(platform, text), error => error.message === hint(platform))
    assert.doesNotMatch(hint(platform), /example|示例/)
  }
})
