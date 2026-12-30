import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source=file=>readFileSync(new URL('../entry/src/main/ets/'+file,import.meta.url),'utf8')
const preview=source('media/Preview.ets')
const decoder=preview.slice(preview.indexOf('export function decodeBytes'),preview.indexOf('export async function readBytes'))
const code=[source('media/MediaFormat.ts'),source('core/Links.ts'),decoder].join('\n')
  .replace(/^import .*$/gm,'').replace(/^export /gm,'')
const util={TextDecoder:{create(encoding,options){
  assert.equal(options.fatal,true)
  const decoder=new TextDecoder(encoding,options)
  return {decodeToString:(bytes,opts)=>decoder.decode(bytes,opts)}
}}}
const {kind,decodeBytes,previewDocument,mimeOf,textDocumentName}=new Function('util',
  stripTypeScriptTypes(code,{mode:'transform'})+'\nreturn {kind,decodeBytes,previewDocument,mimeOf,textDocumentName}')(util)
const bytes=value=>new TextEncoder().encode(value)
const read=(value,partial=false)=>previewDocument(typeof value==='string'?bytes(value):value,partial)

test('text preview dispatch matches upstream candidate names without intercepting transport streams',()=>{
  for(const name of ['README','LICENSE','License.zip','MakeFile','Dockerfile','.gitattributes','.bashrc','.env',
    'notes.lrc','dir/main.Go','source.TOML','book.txt.ZIP','main.ts.zip','demo.ets','sub.SSA','说明.markdown','a.svg','a.tsx']) {
    assert.ok(textDocumentName(name),name)
    assert.equal(kind(name),'preview',name)
  }
  for(const suffix of ['yml','jsonc','sh','css','tsv','kt','conf','m3u','h','pyw','scss','psm1']) {
    assert.equal(mimeOf(suffix),'text/plain',suffix)
  }
  assert.equal(kind('clip.ts'),'media')
  assert.equal(mimeOf('ts'),'video/mp2t')
  for(const name of ['data.zip','a.rar','demo.md.zip.zip','run.hap','dir.go/file','video.mp4.zip']) assert.equal(kind(name),'file',name)
})

test('GBK, UTF-8 and both UTF-16 byte orders are decoded as text without BOM, including split range endings',()=>{
  assert.deepEqual(read('\ufeff甲\r\n乙\r丙'),{encoding:'UTF-8',text:'甲\n乙\n丙',partial:false})
  assert.deepEqual(read(new Uint8Array([0xd6,0xd0,0xce,0xc4])),{encoding:'GBK',text:'中文',partial:false})
  assert.equal(read(new Uint8Array([0xd6,0xd0,0xce]),true).text,'中')
  const le=Buffer.from('\ufeff中文📝','utf16le')
  assert.deepEqual(read(le),{encoding:'UTF-16 LE',text:'中文📝',partial:false})
  assert.equal(read(Buffer.from(le).swap16()).encoding,'UTF-16 BE')
  assert.equal(read(le.subarray(0,le.length-2),true).text,'中文')
  assert.throws(()=>read(le.subarray(0,le.length-1)),/encoding/)
  const sample=bytes('网易📝')
  for(let n=1;n<=3;n++) assert.equal(read(sample.subarray(0,sample.length-n),true).text,'网易')
  assert.equal(read('').text,'')
})

test('real archive signatures and binary control bytes are never displayed as text',()=>{
  for(const head of ['504b0304','504b0506','504b0708','52617221','377abcaf','1f8b']) {
    const value=Buffer.from('ffff'+head+'1234','hex').subarray(2)
    assert.throws(()=>read(value),/archive/)
  }
  for(const value of ['\0','prefix\u0007','\x7f','\u000b',Buffer.from('\ufeff\u0000','utf16le')]) {
    assert.throws(()=>read(value),/binary/)
  }
  assert.throws(()=>read(new Uint8Array([0xff,0x01])),/encoding/)
})

test('bounds count visible text, preserve full characters and leave sidecar timing data intact',()=>{
  const line='中'.repeat(11999)
  const limited=read(line+'📝x\nrest')
  assert.equal(limited.partial,true)
  assert.equal(limited.text,line)
  assert.equal(read('a'.repeat(12000)+'\nend').partial,false)
  const exact='x\n'.repeat(9999)+'last'
  assert.equal(read(exact).partial,false)
  assert.deepEqual(read(exact+'\nextra'),{text:exact,encoding:'UTF-8',partial:true})
  const many=('a'.repeat(9999)+'\n').repeat(25)
  assert.equal(read(many).partial,false)
  assert.equal(read(many+'!').text,many)
  assert.equal(read(many+'!').partial,true)
  assert.equal(read(many.slice(0,-1)+'📝').text,many.slice(0,-1))
  assert.equal(decodeBytes(bytes(exact+'\nextra')),exact+'\nextra')
  assert.equal(read('首段',true).partial,true)
})
