// Synthetic, already sorted directory. Neither building the list nor opening
// a selector may call a file resolver.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { test } from 'node:test'
import { extension, mimeOf, filePreviewCategory } from '../entry/src/main/ets/media/MediaFormat.ts'

const source = name => readFileSync(new URL('../entry/src/main/ets/' + name, import.meta.url), 'utf8')
  .replace(/^import .+$/gm, '').replace(/^export /gm, '')
const code = ['core/Links.ts', 'cloud/FolderPlaylist.ets'].map(source).join('\n')
const { captionName, MAX_CAPTION_BYTES, orderedCaptions } = new Function(stripTypeScriptTypes(source('media/FolderCaptions.ets'),
  { mode: 'transform' }) + '\nreturn { captionName, MAX_CAPTION_BYTES, orderedCaptions }')()
const build = new Function('extension', 'mimeOf', 'filePreviewCategory', 'captionName', 'MAX_CAPTION_BYTES', 'orderedCaptions',
  stripTypeScriptTypes(code, { mode: 'transform' }) + '\nreturn folderPlaylist')
const file = (id, name, fields = {}) => ({ id, name, folder: false, bytes: 1024, download: '', ...fields })

function fixture() {
  const matched = [], bound = [], opened = []
  const playlist = build(extension, mimeOf, filePreviewCategory, captionName, MAX_CAPTION_BYTES, (title, tracks, auto) => {
    matched.push(title)
    return orderedCaptions(title, tracks, auto)
  })
  function authorize(row) {
    const id = row.id
    bound.push(row)
    if (id === 'unavailable') return undefined
    return async current => {
      if (!current()) throw new Error('cancelled')
      opened.push(id)
      return { url: 'https://fresh.invalid/' + id, headers: {}, bytes: 1024 }
    }
  }
  return { list: (rows, selected, direct = true) => playlist(rows, selected, direct, authorize, true), matched, bound, opened }
}

test('keep directory order and bind identical titles by file ID, with no old address in the playlist', async () => {
  const s = fixture()
  const rows = [file('A', '03.MKV'), file('B', '03.MKV', { grant: '777', download: 'https://old.invalid/tmp',
    thumbnail: 'https://old.invalid/img', headers: { Authorization: 'old' } }), file('C', '01.mp4', { exactBytes: false })]
  const result = s.list(rows, rows[1])
  assert.equal(result.initial, 1)
  assert.deepEqual(result.items, rows.map(row => ({ title: row.name, url: '' })))
  assert.equal(s.bound[1], rows[1])
  assert.equal(result.episode(2).bytes, 0)
  assert.equal(result.episode(0).bytes, 1024)
  assert.equal(JSON.stringify(result).includes('old'), false)
  assert.deepEqual(Object.keys(result.episode(1)).sort(), ['bytes', 'refresh', 'sourceIndex', 'title'])
  assert.equal(result.episode(1).sourceIndex, 1)
  rows[1].name = 'replaced.mp4'
  rows.length = 0
  assert.equal(result.episode(1).title, '03.MKV')
  assert.deepEqual(s.opened, [])
  await assert.rejects(result.episode(1).refresh(() => false), /cancelled/)
  await result.episode(1).refresh(() => true)
  assert.deepEqual(s.opened, ['B'])
  for (const i of [-1, 3, 1.25, NaN, Infinity, '1', 'length']) {
    assert.equal(result.episode(i), undefined)
    assert.deepEqual(result.subtitles(i), [])
  }
})

test('pick only accessible media of the same type and workspace, respecting the row download flag', () => {
  const s = fixture()
  const publicFile = { download: 'https://example.invalid/one', spaceId: 'room' }
  const pick = file('song', 'song.FLAC', publicFile)
  const rows = [pick, file('other', 'track.M4A', publicFile), file('direct', 'last.ogg', { spaceId: 'room' }),
    file('unavailable', 'gone.mp3', publicFile), file('movie', 'movie.mov', publicFile),
    file('blocked', 'blocked.mp3', { ...publicFile, downloadBlocked: true }),
    file('x', 'space.wav', { ...publicFile, space: true }), file('song', 'dir.mp3', { ...publicFile, folder: true }),
    file('other-space', 'track.ape', { ...publicFile, spaceId: 'elsewhere' }), file('', 'empty.mp3', publicFile)]
  const titles = direct => s.list(rows, pick, direct).items.map(item => item.title)
  assert.deepEqual(titles(false), ['song.FLAC', 'track.M4A'])
  assert.deepEqual(titles(true), ['song.FLAC', 'track.M4A', 'last.ogg'])
  assert.deepEqual(new Set(s.bound.map(row => row.id)), new Set(['song', 'other', 'direct', 'unavailable']))
  assert.equal(s.list(rows, rows[2], false), undefined)
  assert.equal(s.list(rows, rows[3]), undefined)
})

test('reject missing, ambiguous and changed selections and exclude all collisions, including blocked duplicates', () => {
  const s = fixture()
  const pick = file('pick', 'show.mp4', { grant: '419', modified: 20, contentRevision: 'v1', md5: 'a'.repeat(32) })
  const other = file('other', 'next.mp4')
  const rows = [pick, file('bad', 'copy.mp4'), file('bad', 'x.txt', { downloadBlocked: true }),
    file('hls', 'list.M3U8'), other]
  assert.deepEqual(s.list(rows, pick).items.map(item => item.title), [pick.name, other.name])
  assert.equal(s.list([...rows, { ...pick }], pick), undefined)
  assert.equal(s.list([...rows, { ...pick, bytes: 12 }], pick), undefined)
  for (const conflict of [{ id: 'removed' }, { name: 'show2.mp4' }, { bytes: 1025 }, { modified: 21 },
    { grant: '420' }, { md5: 'b'.repeat(32) }, { contentRevision: 'v2' }, { spaceId: 'new' },
    { folder: true }, { downloadBlocked: true }, { exactBytes: false }]) {
    assert.equal(s.list(rows, { ...pick, ...conflict }), undefined)
  }
  for (const ext of ['m3u8', 'srt', 'pdf']) {
    const first = file('first', 'part1.' + ext)
    assert.equal(s.list([first, file('last', 'part2.' + ext)], first), undefined)
  }
})

test('a malformed neighbor cannot prevent opening valid filenames with literal punctuation', () => {
  const s = fixture()
  const pick = file('first', '歌曲 #01.mp3')
  const rows = [pick, file(2, 'bad.mp3'), file('bad', undefined), file('last', '歌曲 #02.mp3'),
    file('path', 'https://old.invalid/song.mp3'), file('invalid', 'size.mp3', { bytes: -1 })]
  assert.deepEqual(s.list(rows, pick).items.map(item => item.title), [pick.name, '歌曲 #02.mp3'])
})

test('match sidecars on demand per episode, with the size limit applied only to known lengths', async () => {
  const s = fixture()
  const first = file('1', '第一集.mp4'), second = file('2', '第二集.mp4')
  const limit = 8 * 1024 * 1024
  const rows = [first, second, file('cn', '第一集.cn.SRT', { bytes: limit }),
    file('large', '第一集.big.srt', { bytes: limit + 1 }), file('other', '第二集.en.vtt'),
    file('guess', '第一集.en.VTT', { bytes: limit + 1, exactBytes: false }),
    file('forbidden', '第一集.vtt', { downloadBlocked: true }), file('unavailable', '第一集.en.srt'),
    file('wrong', '第一集.ass'), file('else', '第一集.srt', { spaceId: 'different' }),
    file('dup', '第一集.srt'), file('dup', '第二集.srt')]
  const list = s.list(rows, first)
  assert.deepEqual(s.matched, [])
  const captions = list.subtitles(0)
  assert.deepEqual(captions.map(item => [item.title, item.bytes]), [['第一集.ass', 1024], ['第一集.cn.SRT', limit],
    ['第一集.en.VTT', 0], ['第二集.en.vtt', 1024]])
  assert.equal(captions.some(item => item.automatic), false)
  assert.deepEqual(list.subtitles(1).map(item => item.title), ['第二集.en.vtt', '第一集.ass', '第一集.cn.SRT', '第一集.en.VTT'])
  assert.equal(list.subtitles(1)[0].automatic, true)
  assert.deepEqual(s.opened, [])
  await captions[2].refresh(() => true)
  assert.deepEqual(s.opened, ['guess'])
})

test('single item keeps other accessible subtitles for manual selection, including later pages', () => {
  const s = fixture()
  const pick = file('one', 'clip.mp4', { download: 'https://example.invalid/clip' })
  const other = s.list([pick, file('other', 'else.srt')], pick).subtitles(0)
  assert.equal(other[0].title, 'else.srt')
  assert.equal(other[0].automatic, undefined)
  assert.equal(s.list([pick, file('locked', 'clip.srt')], pick, false), undefined)
  const captions = ['zh', 'cn', 'en', 'ja', 'tw', 'chs', 'cht', 'eng', 'english', 'forced',
    'sdh', '字幕', '中英', '简体', '双语', '繁体', '繁中', '简中'].map(label => file(label, 'clip.' + label + '.srt'))
  const list = s.list([pick, ...captions], pick)
  assert.equal(list.initial, 0)
  assert.deepEqual(list.subtitles(0).map(item => item.title).sort(), captions.map(item => item.name).sort())
  assert.equal(list.subtitles(0).some(item => item.automatic), false)
})

test('automatic choice needs one highest score, exact size and explicit read-only permission', () => {
  const track = title => ({ title, bytes:1, refresh:assert.fail })
  const choices = ['01.en.srt', '01.zh.ssa', '02.zh.vtt'].map(track)
  const best = orderedCaptions('01.mkv', choices, true)
  assert.deepEqual(best.map(row => row.title), ['01.zh.ssa','01.en.srt','02.zh.vtt'])
  assert.equal(best[0].automatic, true)
  assert.equal(choices.some(row => row.automatic), false)
  assert.equal(orderedCaptions('01.mkv', choices, false)[0].automatic, undefined)
  assert.equal(orderedCaptions('01.mkv', [...choices,track('01.chs.ass')], true)[0].automatic, undefined)
  assert.equal(orderedCaptions('01.mkv', [{ ...choices[1], bytes:0 }], true)[0].automatic, undefined)
  assert.equal(orderedCaptions('01.mkv', [{ ...choices[1], bytes:MAX_CAPTION_BYTES + 1 }], true)[0].automatic, undefined)
  assert.equal(orderedCaptions('03.mkv', choices, true).some(row => row.automatic), false)
})
