// AGPL-3.0-only. Extension candidates follow lib/domain/file_types.dart.
// The caller checks archive signatures and the whole-document text budget.
export interface TextRun {
  text: string
  tone: string
}

export function textLanguage(name: string): string {
  const base = name.slice(Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\')) + 1).toLowerCase()
  const file = base.endsWith('.zip') ? base.slice(0, -4) : base
  switch (file.slice(file.lastIndexOf('.') + 1)) {
    case 'js': case 'mjs': case 'cjs': case 'jsx': return 'JavaScript'
    case 'ts': case 'tsx': return 'TypeScript'
    case 'ets': return 'ArkTS'
    case 'py': case 'pyw': return 'Python'
    case 'sh': case 'bash': case 'zsh': return 'Bash'
    case 'ps1': case 'psm1': return 'PowerShell'
    case 'dart': return 'Dart'
    case 'java': return 'Java'
    case 'kt': case 'kts': return 'Kotlin'
    case 'c': case 'h': return 'C'
    case 'cpp': case 'cc': case 'hpp': return 'C++'
    case 'cs': return 'C#'
    case 'go': return 'Go'
    case 'rs': return 'Rust'
    case 'php': return 'PHP'
    case 'rb': return 'Ruby'
    case 'lua': return 'Lua'
    case 'swift': return 'Swift'
    case 'sql': return 'SQL'
    case 'json': return 'JSON'
    case 'jsonc': return 'JSONC'
    case 'yaml': case 'yml': return 'YAML'
    case 'xml': return 'XML'
    case 'html': case 'htm': return 'HTML'
    case 'svg': return 'SVG'
    case 'vue': return 'Vue'
    case 'css': return 'CSS'
    case 'scss': return 'SCSS'
    case 'ini': return 'INI'
    case 'toml': return 'TOML'
    case 'bat': case 'cmd': return 'Batch'
    case 'md': case 'markdown': return 'Markdown'
    default: return ''
  }
}

function keywords(lang: string): string | undefined {
  const flow = 'if else for while break continue return '
  const types = flow + 'switch case default do const static int float double char void long struct enum '
  const object = flow + 'class new this try catch finally throw import private public protected static '
  switch (lang) {
    case 'javascript': case 'typescript': case 'arkts':
      return object + 'let var const function async await export from default switch case extends interface type in of'
    case 'python': return flow + 'def class import from as with try except finally raise yield lambda async await in is elif and or not pass'
    case 'bash': return 'if then elif else fi case esac for while in do done function local export echo exit'
    case 'powershell': return flow + 'function param foreach switch in try catch finally throw filter begin process end'
    case 'dart': return object + 'final const var extends mixin async await void'
    case 'java': return object + types + 'package final extends implements throws boolean'
    case 'kotlin': return object + 'fun val var package when object data is in suspend'
    case 'c': case 'c++': return types + 'include define typedef unsigned signed class new delete namespace using template auto bool'
    case 'c#': return object + types + 'using namespace string bool var async await'
    case 'go': return flow + 'func package import const var type struct map range go defer select chan switch case'
    case 'rust': return flow + 'fn let mut pub use mod struct enum impl match trait const loop move async await in'
    case 'php': return object + 'function echo use namespace foreach as const'
    case 'ruby': return flow + 'def end do class module require in unless elsif yield begin rescue ensure'
    case 'lua': return flow + 'local function then end do elseif in until repeat and or not'
    case 'swift': return flow + 'func var let import class struct enum switch case guard in protocol extension async await'
    case 'sql': return 'select distinct from as join on left right inner outer where and or not in is group order by asc desc limit having insert into values update set delete create table drop alter case when then else end'
    case 'batch': return 'echo set if else for in do goto call exit shift pause'
    case 'css': case 'scss': return 'important media import supports keyframes'
    case 'xml': case 'html': case 'svg': case 'vue': case 'markdown':
    case 'json': case 'jsonc': case 'yaml': case 'ini': case 'toml': return ''
    default: return undefined
  }
}

// Only scan a bounded line. An unfinished quoted span has no reliable end.
function quoteEnd(line: string, start: number, lang: string): number {
  const quote = line[start]
  const doubled = lang === 'sql' || lang === 'powershell'
  const escape = lang === 'powershell' ? '\x60' : '\\'
  for (let i = start + 1; i < line.length; i++) {
    if (line[i] === escape) i++
    else if (line[i] === quote) {
      if (doubled && line[i + 1] === quote) i++
      else return i + 1
    }
  }
  return -1
}

export function syntaxRuns(line: string, language: string): TextRun[] {
  if (!line) return []
  const plain: TextRun[] = [{ text: line, tone: '' }]
  if (!language || line.length > 2048 || /[\r\n]/.test(line)) return plain
  const lang = language.toLowerCase()
  const list = keywords(lang)
  if (list === undefined) return plain
  const words = ' ' + list + ' '
  if (lang === 'markdown' && /^ {0,3}#{1,6}(?:\s|$)/.test(line)) return [{ text: line, tone: 'keyword' }]
  if (lang === 'batch' && /^\s*(?:@?rem(?:\s|$)|::)/i.test(line)) return [{ text: line, tone: 'comment' }]
  const markup = ['xml', 'html', 'svg', 'vue'].includes(lang)
  const hash = ['python', 'ruby', 'bash', 'powershell', 'yaml', 'ini', 'toml', 'php'].includes(lang)
  const slash = ['javascript', 'typescript', 'arkts', 'dart', 'java', 'kotlin', 'c', 'c++', 'c#', 'go',
    'rust', 'swift', 'php', 'jsonc', 'scss'].includes(lang)
  const backtick = ['javascript', 'typescript', 'arkts', 'go', 'markdown', 'sql'].includes(lang)
  const fold = ['sql', 'powershell', 'batch'].includes(lang)
  const lex = markup ? /<!--|<\/?[A-Za-z][\w:.-]*|["'>]/g :
    /\/\/|\/\*|--|[#;'"\x60]|[A-Za-z_$\u0080-\uffff][\w$\u0080-\uffff]*|-?(?:0[xX][\da-fA-F]+|0[bB][01]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/g
  const result: TextRun[] = []
  let offset = 0
  let count = 0
  let tag = false
  for (;;) {
    const match = lex.exec(line)
    if (!match) break
    if (++count > 256) return plain
    const at = match.index
    const token = match[0]
    const word = fold ? token.toLowerCase() : token
    let end = lex.lastIndex
    let tone = ''
    if (lang === 'markdown' && token !== '\x60') continue
    if (token === '<!--' || token === '/*' && (slash || lang === 'css' || lang === 'sql')) {
      const marker = markup ? '-->' : '*/'
      const close = line.indexOf(marker, end)
      end = close < 0 ? line.length : close + marker.length
      tone = 'comment'
    } else if (slash && token === '//' && line[at - 1] !== ':' || hash && token === '#' || lang === 'ini' && token === ';' ||
      token === '--' && (lang === 'sql' || lang === 'lua')) {
      end = line.length
      tone = 'comment'
    } else if (markup && token[0] === '<') {
      tag = true
      tone = 'keyword'
    } else if (markup && token === '>') tag = false
    else if ((tag || !markup) && (token === '"' || token === "'" && lang !== 'json' && lang !== 'jsonc' ||
      backtick && token === '\x60')) {
      end = quoteEnd(line, at, lang)
      if (end < 0) return plain
      tone = 'literal'
    } else if (/^-?\d/.test(token)) tone = 'number'
    else if (/^(?:true|false|null|nil|True|False|None|undefined|\$true|\$false|\$null)$/.test(word)) tone = 'literal'
    else if (words.includes(' ' + word + ' ')) tone = 'keyword'
    if (!tone) continue
    if (result.length + (offset < at ? 2 : 1) > 64) return plain
    if (offset < at) result.push({ text: line.slice(offset, at), tone: '' })
    result.push({ text: line.slice(at, end), tone })
    lex.lastIndex = end
    offset = end
  }
  if (offset < line.length) {
    if (result.length === 64) return plain
    result.push({ text: line.slice(offset), tone: '' })
  }
  return result
}
