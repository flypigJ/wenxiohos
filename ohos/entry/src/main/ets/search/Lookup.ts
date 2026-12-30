// Small data-only interpreter for search rules. No JavaScript, arbitrary
// regular expressions, credentials or detail-page executors are accepted.
import { parseLinks } from '../core/Links'

export interface Field {
  path?: string
  selector?: string
  pick?: string
  attr?: string
  prefix?: string
  regex?: string
  transform?: string
}
export interface Mapping {
  title: Field
  detailUrl: Field
  pass?: Field
  otherInfo?: Field
}
export interface RuleBody {
  type?: string
  data?: object
}
export interface RequestSpec {
  method?: string
  path: string
  body?: RuleBody
}
export interface Format {
  type?: string
  transform?: string
}
export interface Step {
  request: RequestSpec
  response?: Format
  list?: Field
  map: Mapping
  timeout?: number
  stopIf?: string
  itemTransform?: string
  retryOnEmpty?: boolean
}
export interface Source {
  key: string
  name: string
  baseUrl: string
  kind: string
  search: Step
}
interface Group {
  rules: Source[]
}
export interface SearchHit {
  title: string
  link: string
  pass: string
  info: string
  origin: string
}
export interface Query {
  url: string
  post: boolean
  data: string
  timeout: number
}

export function githubSource(): Source {
  return {
    key: 'github', name: 'GitHub', kind: 'repo', baseUrl: 'https://api.github.com',
    search: {
      request: { path: '/search/repositories?q=${keyword}&page=${page}&per_page=25' },
      response: { type: 'json' }, list: { path: 'items' },
      map: { title: { path: 'full_name' }, detailUrl: { path: 'html_url' }, otherInfo: { path: 'description' } }
    }
  }
}

// Public HTTPS domain names only. Reject credentials, custom local schemes,
// numeric addresses, invalid labels and local names.
export function originOK(base: string): boolean {
  if (typeof base !== 'string' || base.length > 260) return false
  const m = /^https:\/\/([a-z0-9.-]+)(?::([0-9]{1,5}))?$/.exec(base)
  if (!m || (m[2] && (Number(m[2]) < 1 || Number(m[2]) > 65535))) return false
  const parts = m[1].split('.')
  const tld = parts[parts.length - 1]
  return parts.length >= 2 && /^[a-z]{2,63}$/.test(tld) &&
    !['localhost', 'local', 'internal', 'home', 'lan', 'arpa'].includes(tld) &&
    parts.every((p: string) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(p))
}

function allowed(row: Source): boolean {
  if (!row || typeof row.name !== 'string' || typeof row.key !== 'string' || !/^[a-zA-Z0-9_-]{1,64}$/.test(row.key) ||
    row.key === 'github' || !originOK(row.baseUrl) || !['disk', 'magnet'].includes(row.kind)) return false
  const step = row.search
  const request = step.request
  if (!step.map.title || !step.map.detailUrl || typeof request.path !== 'string' ||
    !/^\/(?!\/)/.test(request.path) || /[\s\\#]/.test(request.path) || request.path.length > 2048) return false
  if (!['GET', 'POST'].includes(request.method || 'GET') ||
    !['json', 'html'].includes(step.response?.type || 'html') ||
    !['', 'base64Decode'].includes(step.response?.transform || '')) return false
  if (request.method === 'POST' && (!request.body?.data || (request.body.type || 'json') !== 'json')) return false
  if (/[?&](?:access_token|refresh_token|token|authorization|password|cookie|api[_-]?key)=/i.test(request.path)) return false
  if (request.body && /"(?:token|password|authorization|cookie|api[_-]?key)"\s*:/i.test(JSON.stringify(request.body))) return false
  const fields: (Field | undefined)[] = [step.map.title, step.map.detailUrl, step.map.otherInfo, step.map.pass]
  for (const field of fields) {
    if (!field) continue
    if (field.regex && field.regex !== '(https://[^\\s]+)') return false
    if (!['', 'trim', 'collapseSpace', 'stripTags', 'stripEm', 'htmlUnescape'].includes(field.transform || '')) return false
  }
  return true
}

export function readSources(text: string): Source[] {
  if (text.length > 512 * 1024) throw new Error('规则过大')
  const raw = JSON.parse(text) as Group
  const list: Source[] = Array.isArray(raw) ? raw as Source[] : Array.isArray(raw.rules) ? raw.rules : [JSON.parse(text) as Source]
  const sources: Source[] = []
  for (const row of list.slice(0, 64)) {
    try {
      if (!allowed(row) || sources.some((s: Source) => s.key === row.key)) continue
      const step = row.search
      const req = step.request
      // Only persist the search step and omit server-supplied headers and detail executors.
      const filtered: Source = {
        key: row.key, name: row.name.replace(/[\u0000-\u001f\u202a-\u202e]/g, '').trim().slice(0, 38),
        baseUrl: row.baseUrl, kind: row.kind,
        search: {
          request: { path: req.path, method: req.method || 'GET', body: req.body },
          map: step.map, list: step.list, response: step.response, timeout: step.timeout,
          retryOnEmpty: step.retryOnEmpty === true, itemTransform: step.itemTransform, stopIf: step.stopIf
        }
      }
      if (filtered.name && JSON.stringify(filtered).length < 10000) sources.push(filtered)
    } catch (_) {
      // One invalid entry does not discard the rest of the group.
    }
  }
  return sources
}

export function queryFor(rule: Source, term: string, page: number): Query {
  const path = rule.search.request.path
  const post = rule.search.request.method === 'POST'
  const encoded = encodeURIComponent(term)
  const template = JSON.stringify(rule.search.request.body?.data || {})
  const raw = JSON.stringify(term).slice(1, -1)
  const data = template.replace(/\$\{(keyword|keywordRaw|page|baseUrl)\}/g, (m: string, key: string) =>
    key === 'page' ? String(page) : key === 'baseUrl' ? rule.baseUrl : key === 'keyword' ? encoded : raw)
  const resource = path.replace(/\$\{(keyword|keywordRaw|page)\}/g, (m: string, key: string) =>
    key === 'page' ? String(page) : encoded)
  return {
    url: rule.baseUrl + resource, post: post, data: post ? data : '',
    timeout: Math.max(5, Math.min(30, Number(rule.search.timeout) || 10)) * 1000
  }
}

function clean(value: string): string {
  return value.replace(/<[^<>]{1,500}>/g, '').replace(/&nbsp;/ig, ' ').replace(/&lt;/ig, '<')
    .replace(/&gt;/ig, '>').replace(/&quot;/ig, '"').replace(/&#(?:39|x27);/ig, "'")
    .replace(/&amp;/ig, '&').replace(/\s+/g, ' ').trim()
}

function at(value: object, path: string): object | undefined {
  let current = value
  if (!path) return value
  for (const part of path.split('.').slice(0, 20)) {
    if (!current || typeof current !== 'object' || !Object.prototype.hasOwnProperty.call(current, part)) return undefined
    current = (current as Record<string, object>)[part]
  }
  return current
}

class Tag {
  tag: string = ''
  attrs: Map<string, string> = new Map<string, string>()
  parent: number = -1
  first: number = 0
  last: number = 0
  end: number = 0
}

// Tokenize just enough HTML to resolve bounded tag, .class, #id, descendant
// and child selectors. No page execution or subresource requests.
function tokenize(html: string): Tag[] {
  const nodes: Tag[] = []
  const stack: number[] = []
  const token = /<(\/?)([\w-]+)([^<>]{0,2048})>/g
  const attribute = /([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/g
  let m = token.exec(html)
  while (m && nodes.length < 15000) {
    const tag = m[2].toLowerCase()
    if (m[1] === '/') {
      let pos = stack.length - 1
      while (pos >= 0 && nodes[stack[pos]].tag !== tag) pos--
      if (pos >= 0) {
        while (stack.length > pos) {
          const n = nodes[stack.pop() as number]
          n.last = m.index
          n.end = nodes.length
        }
      }
    } else {
      const node = new Tag()
      node.tag = tag
      node.first = token.lastIndex
      node.last = node.first
      node.end = nodes.length + 1
      node.parent = stack.length ? stack[stack.length - 1] : -1
      let pair = attribute.exec(m[3])
      while (pair) {
        node.attrs.set(pair[1].toLowerCase(), pair[2] || pair[3] || pair[4] || '')
        pair = attribute.exec(m[3])
      }
      nodes.push(node)
      if (!['img', 'br', 'hr', 'meta', 'input', 'link', 'source', 'area', 'wbr', 'base'].includes(tag) &&
        !m[3].endsWith('/') && stack.length < 50) {
        stack.push(nodes.length - 1)
      }
    }
    m = token.exec(html)
  }
  for (const id of stack) {
    nodes[id].last = html.length
    nodes[id].end = nodes.length
  }
  return nodes
}

function same(node: Tag, selector: string): boolean {
  const bits = /^([\w-]*)(?:([.#])([\w-]+))?$/.exec(selector)
  if (!bits || bits[1] && bits[1] !== node.tag) return false
  if (bits[2] === '.') return (node.attrs.get('class') || '').split(/\s+/).includes(bits[3])
  if (bits[2] === '#') return node.attrs.get('id') === bits[3]
  return bits[1].length > 0
}

function matches(nodes: Tag[], n: number, selector: string): boolean {
  const parts = selector.trim().split(/\s+/)
  if (parts.length > 6 || !same(nodes[n], parts[parts.length - 1])) return false
  for (let i = parts.length - 2; i >= 0; i--) {
    n = nodes[n].parent
    if (parts[i] === '>') {
      i--
      if (i < 0 || n < 0 || !same(nodes[n], parts[i])) return false
    } else {
      while (n >= 0 && !same(nodes[n], parts[i])) n = nodes[n].parent
      if (n < 0) return false
    }
  }
  return true
}

function fieldOf(value: string, f: Field, base: string): string {
  const cleanText = clean(value.slice(0, 8192))
  const result = f.regex ? /https:\/\/[^\s<>"']+/.exec(cleanText)?.[0] || '' : cleanText
  if (!result || !f.prefix || /^(?:https?:|magnet:)/i.test(result)) return result
  const prefix = f.prefix.replace('${baseUrl}', base)
  return prefix.endsWith('/') && result.startsWith('/') ? prefix + result.slice(1) : prefix + result
}

function extract(input: object, f: Field | undefined, base: string): string {
  if (!f) return ''
  const leaf = at(input, f.path || '')
  const value = Array.isArray(leaf) ? leaf[0] : leaf
  return fieldOf(typeof value === 'string' || typeof value === 'number' ? String(value) : '', f, base)
}

function extractHtml(html: string, nodes: Tag[], parent: number, f: Field | undefined, base: string): string {
  if (!f) return ''
  let target = parent
  if (f.selector) {
    target++
    while (target < nodes[parent].end && !matches(nodes, target, f.selector)) target++
    if (target >= nodes[parent].end) return ''
  }
  const node = nodes[target]
  const value = f.pick === 'attr' ? node.attrs.get(f.attr || '') || '' : html.slice(node.first, Math.min(node.last, node.first + 8192))
  return fieldOf(value, f, base)
}

export function searchSharePass(link: string, pass: string): string {
  // Use the same provider and embedded-code rules as opening a search result.
  // A rejected label must not prevent another source from filling in the code.
  const label = typeof pass === 'string' && /^[A-Za-z0-9]{1,12}$/.test(pass) ? pass : ''
  const parsed = parseLinks(label ? link + ' 提取码: ' + label : link)
  if (parsed.length !== 1) return ''
  // External result pages are copied as text, without a native provider parser.
  return parsed[0].platform === 'direct' ? label : parsed[0].code
}

function addHit(results: SearchHit[], source: Source, title: string, link: string, pass: string, info: string): void {
  if (!title || !link || link.length > 4096 || /[\s\\\x00-\x1F]/.test(link)) return
  let url = link
  if (source.kind === 'magnet') {
    if (source.search.itemTransform === 'magnetHash' && !url.startsWith('magnet:')) {
      const hash = /\b[0-9a-f]{40}\b/i.exec(url + ' ' + info)
      if (hash) url = 'magnet:?xt=urn:btih:' + hash[0]
    }
    if (!/^magnet:\?xt=urn:btih:(?:[0-9a-f]{40}|[a-z2-7]{32})(?:&|$)/i.test(url)) return
  } else {
    if (url.startsWith('/') && !url.startsWith('//')) url = source.baseUrl + url
    const origin = /^https:\/\/[^/?#]+/.exec(url)
    if (!origin || !originOK(origin[0])) return
  }
  const existing = results.find((r: SearchHit) => r.link === url)
  const code = source.kind === 'disk' ? searchSharePass(url, pass) : ''
  if (existing) {
    if (code && !existing.pass) existing.pass = code
    return
  }
  results.push({
    title: title.slice(0, 240), link: url, pass: code,
    info: info.slice(0, 160), origin: source.name
  })
}

export function hits(rule: Source, text: string): SearchHit[] {
  const step = rule.search
  if (step.stopIf && text.includes(step.stopIf)) throw new Error('来源要求登录')
  const base = rule.baseUrl
  const out: SearchHit[] = []
  const m = step.map
  if (step.response?.type === 'json') {
    const body = JSON.parse(text) as object
    let list = at(body, step.list?.path || '')
    for (const fallback of ['data', 'list', 'items', 'result', 'records', 'rows']) {
      if (Array.isArray(list)) break
      list = at(body, fallback)
    }
    if (!Array.isArray(list)) throw new Error('来源没有返回结果列表')
    for (const row of (list as object[]).slice(0, 120)) {
      addHit(out, rule, extract(row, m.title, base), extract(row, m.detailUrl, base),
        extract(row, m.pass, base), extract(row, m.otherInfo, base))
    }
  } else {
    const selector = step.list?.selector
    if (!selector) return []
    const nodes = tokenize(text)
    for (let i = 0; i < nodes.length && out.length < 80; i++) {
      if (!matches(nodes, i, selector)) continue
      addHit(out, rule, extractHtml(text, nodes, i, m.title, base), extractHtml(text, nodes, i, m.detailUrl, base),
        extractHtml(text, nodes, i, m.pass, base), extractHtml(text, nodes, i, m.otherInfo, base))
      i = nodes[i].end - 1
    }
  }
  return out
}

export function filterHits<T extends SearchHit>(items: T[], include: string, exclude: string, domain: string): T[] {
  const added = include.toLowerCase().split(/\s+/).filter((s: string) => s !== '')
  const blocked = exclude.toLowerCase().split(/\s+/).filter((s: string) => s !== '')
  return items.filter((item: T) => {
    const value = (item.title + ' ' + item.info).toLowerCase()
    return (!domain || item.link.split('/')[2] === domain) && added.every((word: string) => value.includes(word)) &&
      !blocked.some((word: string) => value.includes(word))
  })
}
