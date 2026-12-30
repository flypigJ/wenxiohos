import assert from 'node:assert/strict'
import { test } from 'node:test'
import { syntaxRuns, textLanguage } from '../entry/src/main/ets/media/TextSyntax.ts'

const languages={
  JavaScript:'js mjs cjs jsx',TypeScript:'ts tsx',Python:'py pyw',Bash:'sh bash zsh',
  PowerShell:'ps1 psm1',Dart:'dart',Java:'java',Kotlin:'kt kts',C:'c h','C++':'cpp cc hpp',
  'C#':'cs',Go:'go',Rust:'rs',PHP:'php',Ruby:'rb',Lua:'lua',Swift:'swift',SQL:'sql',JSON:'json',
  JSONC:'jsonc',YAML:'yaml yml',XML:'xml',HTML:'htm html',SVG:'svg',Vue:'vue',CSS:'css',SCSS:'scss',
  INI:'ini',TOML:'toml',Batch:'bat cmd',Markdown:'md markdown',ArkTS:'ets'
}

function checked(line,language){
  const runs=syntaxRuns(line,language)
  assert.equal(runs.map(run=>run.text).join(''),line)
  assert.ok(runs.length<=64)
  for(const run of runs){
    assert.ok(run.text.length>0)
    assert.ok(['','keyword','literal','number','comment'].includes(run.tone))
  }
  return runs
}

test('extensions follow upstream with one optional zip suffix, plus local ArkTS',()=>{
  for(const [language,keys] of Object.entries(languages)){
    for(const ext of keys.split(' ')){
      assert.equal(textLanguage('a.'+ext),language)
      assert.equal(textLanguage('a.js/b\\c.d.'+ext.toUpperCase()+'.ZiP'),language)
    }
  }
  for(const name of ['','README','.gitignore','a.txt','a.bin','a.js/b','a.js.zip.zip','constructor','__proto__']){
    assert.equal(textLanguage(name),'')
  }
})

test('numbers, escaped delimiters, end comments and same-line block comments stay in bounds',()=>{
  const colored=(line,lang)=>checked(line,lang).filter(run=>run.tone).map(run=>[run.text,run.tone])
  assert.deepEqual(colored('  const n=0xff; /* 12 */ return "a\\"//"; // 😀','TypeScript'),[
    ['const','keyword'],['0xff','number'],['/* 12 */','comment'],['return','keyword'],
    ['"a\\"//"','literal'],['// 😀','comment']])
  assert.deepEqual(colored('if 名称: return "#42" # 尾注','Python'),[
    ['if','keyword'],['return','keyword'],['"#42"','literal'],['# 尾注','comment']])
  assert.deepEqual(colored("SeLeCt 'it''s -- fine', -2.5e+3 -- 8",'SQL'),[
    ['SeLeCt','keyword'],["'it''s -- fine'",'literal'],['-2.5e+3','number'],['-- 8','comment']])
  assert.deepEqual(colored('{"ok":true,"n":2} // note','JSONC'),[
    ['"ok"','literal'],['true','literal'],['"n"','literal'],['2','number'],['// note','comment']])
  assert.deepEqual(colored('<p title=">">2 &lt; 3</p><!-- note -->','HTML'),[
    ['<p','keyword'],['">"','literal'],['</p','keyword'],['<!-- note -->','comment']])
  assert.deepEqual(colored('let a = \x60x//y\x60','ArkTS'),[['let','keyword'],['\x60x//y\x60','literal']])
})

test('unknown, unfinished and excessive input falls back to one verbatim plain run',()=>{
  assert.deepEqual(checked('','SQL'),[])
  assert.equal(checked('1 '.repeat(32),'JSON').length,64)
  for(const [line,language] of [['let x = 42',''],['let x = 42','unknown'],['1 '.repeat(33),'JSON'],
    ['const x='+'a'.repeat(2041),'JavaScript'],['a '.repeat(257)+'return 1','JavaScript'],
    ['let x = "unfinished','TypeScript'],['let x =\n 2','Swift']]){
    assert.deepEqual(checked(line,language),[{text:line,tone:''}])
  }
})

test('all language modes preserve every code unit independently across calls',()=>{
  for(const language of Object.keys(languages)){
    for(const line of ['  \t','e\u0301 👩‍💻 \ud83d','\ufeff// 中文\r','𝟘 ß=1.5e2','/* */ //--#',
      '""""','\\\\\x60\x60','a < b && b > c','<script>"return"</script>','!'.repeat(2048)]){
      assert.deepEqual(checked(line,language),checked(line,language))
    }
  }
})
