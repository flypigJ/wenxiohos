// Public search endpoints and their result fields. These descriptors do not
// contain executable rules, remote update code, tokens or per-user data.
import { Source, Field, RequestSpec, readSources } from './Lookup'

function page(key: string, name: string, domain: string, path: string, list: string,
  anchor: string = 'a', title: string = '', stop: string = ''): Source {
  return {
    key, name, baseUrl: 'https://' + domain, kind: 'disk',
    search: { request: { path }, response: { type: 'html' }, list: { selector: list }, stopIf: stop,
      map: { title: { selector: title || anchor }, detailUrl: { selector: anchor, pick: 'attr', attr: 'href', prefix: '${baseUrl}/' } } }
  }
}

function service(key: string, name: string, domain: string, request: RequestSpec, list: string,
  title: string, url: Field, pass?: Field): Source {
  return {
    key, name, baseUrl: 'https://' + domain, kind: 'disk',
    search: { request, response: { type: 'json' }, list: { path: list }, map: { title: { path: title }, detailUrl: url, pass } }
  }
}

export function offlineCatalog(): Source[] {
  const term = '${keyword}'
  const raw = '${keywordRaw}'
  const n = '${page}'
  const cloud: RequestSpec = { method: 'POST', path: '/v1/search',
    body: { type: 'json', data: { 'page': n, 'q': raw } as Record<string, Object> } }
  const params: Record<string, Object> = {
    'style': 'get', 'datasrc': 'search',
    'query': { 'searchtext': raw } as Record<string, Object>,
    'page': { 'pageIndex': n, 'pageSize': 10 } as Record<string, Object>,
    'order': { 'prop': 'id', 'order': 'desc' } as Record<string, Object>
  }
  const fun: RequestSpec = { method: 'POST', path: '/search', body: { type: 'json', data: params } }
  const encoded = service('upyunso', 'UP云搜', 'upapi.juapp9.com',
    { path: '/search?keyword=' + term + '&page=' + n + '&s_type=2' }, 'result.items', 'title', { path: 'page_url' })
  encoded.search.response = { type: 'json', transform: 'base64Decode' }
  const magnet: RequestSpec = { method: 'POST', path: '/api/search',
    body: { type: 'json', data: { 'kw': raw, 'cloud_types': ['magnet'],
      'plugins': ['clxiong', 'qupansou', 'pansearch'], 'res': 'merge' } as Record<string, Object> } }
  const merged = service('pansou_magnet', 'PanSou 磁力聚合', 'so.252035.xyz',
    magnet, 'data.merged_by_type.magnet', 'note', { path: 'url' })
  merged.kind = 'magnet'
  const bt = page('btlm', 'BT联盟', 'cdn.btlm.top:65533', '/s?word=' + term + '&page=' + n, 'ul.list-unstyled')
  bt.kind = 'magnet'
  bt.search.map.detailUrl = { pick: 'attr', attr: 'id', prefix: 'magnet:?xt=urn:btih:' }
  const search = '/search?page=' + n + '&k=' + term + '&s=0&t=-1'
  const rows: Source[] = [
    service('hunhepan', '混合盘', 'api.hunhepan.com', cloud, 'data.list', 'disk_name', { path: 'link' }, { path: 'pass' }),
    page('niceso', '奈斯搜索', 'www.niceso.fun', '/search/?type=all&q=' + term + '&page=' + n, '.search-item', 'a', '', '立即登录'),
    page('qianfan', '千帆搜索', 'pan.qianfan.app', '/search/?pan=all&q=' + term + '&page=' + n, '.search-item', 'a', '', '立即登录'),
    page('pansou', '盘搜搜', 'pansou.cc', '/s/' + term + '-' + n + '.html', '.resource-item', 'h3 a'),
    page('laisoyixia', '来搜一下', 'www.laisoyixia.com', '/s/search?q=' + term + '&currentPage=' + n, '.result-piece'),
    encoded,
    page('yougit', 'YouGit', 'yougit.net', '/search/?q=' + term + '&Time_Name=None&CloudDrive_Name=None&FileType_Name=None&page=' + n,
      '.row .media-body'),
    service('meow', 'Meow', 'meow.tg', { path: '/api/results/query?keyword=' + term + '&page=' + n + '&perPage=5' },
      'finalList', 'source.name_zh', { path: 'results.links' }),
    page('xiaobaipan', '小白盘', 'www.xiaobaipan.com', '/list-' + term + '-p' + n + '.html', 'div.item-list', 'h4 > a'),
    service('funletu', '趣盘搜', 'v.funletu.com', fun, 'data', 'title', { path: 'url' }),
    page('alipansou', '猫狸盘搜', 'www.alipansou.com', search, 'van-row', 'a', 'template'),
    page('cuppaso', '咔帕搜索', 'www.cuppaso.fun', '/search?type=all&keyword=' + term + '&searchType=0&page=' + n,
      '.row-cards > div', '.card-title a'),
    page('sousuopan', '搜索盘', 'www.sousuopan.com', '/search?page=' + n + '&category=&site=&size=0&time=0&keyword=' + term,
      'main .post', '.post-title a'),
    service('sssoou', 'TG中文', 'api.sssoou.com', { path: '/search?q=' + term + '&page=' + n + '&q_type=source&page_size=10' },
      'data.data', 'author_title', { path: 'content_text', regex: '(https://[^\\s]+)' }),
    page('pan131', 'Pan131', 'www.pan131.com', '/yun/' + term + '/?pn=' + n, '.content .nr', 'h2 a'),
    page('xiongdipan', '兄弟盘', 'xiongdipan.com', search, 'van-row'),
    merged, bt
  ]
  return readSources(JSON.stringify(rows))
}
