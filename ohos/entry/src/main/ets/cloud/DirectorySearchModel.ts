// Categories and filename handling follow lib/domain/cloud_search_options.dart
// and lib/domain/file_types.dart.
import { DriveFile } from './Files'

export const directoryTypes: string[] = ['全部', '视频', '文档', '图片', '音频', '压缩包', '文件夹', '其他']

export interface DirectoryGroup {
  path: DriveFile[]
  relative: string
  parent: string
  files: DriveFile[]
}

export interface DirectoryProgress {
  groups: DirectoryGroup[]
  scanned: number
  directories: number
  skipped: number
  partial: boolean
  matches: number
}

const textSuffixes: Set<string> = new Set<string>(('txt text log csv tsv srt lrc conf config properties env vtt ass ssa ' +
  'gitignore gitattributes lock js mjs cjs jsx ts tsx py pyw sh bash zsh ps1 psm1 dart java kt kts c h cpp ' +
  'cc hpp cs go rs php rb lua swift sql json jsonc yaml yml xml html htm svg vue css scss ini toml bat cmd md markdown').split(' '))

function category(file: DriveFile): string {
  if (file.folder) return '文件夹'
  const name = file.name.toLowerCase()
  const ext = name.slice(name.lastIndexOf('.') + 1)
  if (['mp4', 'mkv', 'avi', 'mov', 'flv', 'ts', 'm3u8', 'm4v', 'webm', 'wmv'].includes(ext)) return '视频'
  if (['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'avif'].includes(ext)) return '图片'
  if (['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus'].includes(ext)) return '音频'
  const text = name.endsWith('.zip') ? name.slice(0, -4) : name
  if (['readme', 'license', 'licence', 'makefile', 'dockerfile', '.bashrc', '.zshrc'].includes(text) ||
    textSuffixes.has(text.slice(text.lastIndexOf('.') + 1)) ||
    ['pdf', 'epub', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'odt', 'ods', 'odp', 'rtf'].includes(ext)) return '文档'
  if (['zip', 'rar', '7z', 'gz', 'tar', 'iso'].includes(ext)) return '压缩包'
  return '其他'
}

export function matchesDirectory(file: DriveFile, keyword: string, type: string = '全部'): boolean {
  return (type === '全部' || category(file) === type) && file.name.toLowerCase().includes(keyword.trim().toLowerCase())
}

// Each CloudPanel owns a separate, opt-in history. It is deliberately never
// serialized or mixed with the resource search history sent to public sites.
export class DirectoryHistory {
  private enabled: boolean = false
  private terms: string[] = []
  private current?: () => boolean

  bind(current: () => boolean): void {
    this.clear()
    this.current = current
  }

  isEnabled(): boolean { return this.enabled }

  setEnabled(on: boolean): void {
    this.enabled = on
    if (!on) this.clear()
  }

  list(): string[] {
    if (this.current && !this.current()) this.clear()
    return this.terms.slice()
  }

  add(keyword: string): void {
    const term = keyword.trim()
    if (this.current && !this.current()) { this.clear(); return }
    if (!this.enabled || !term || term.length > 120 || /[\u0000-\u001f\u007f]/.test(term)) return
    this.remove(term)
    this.terms = [term].concat(this.terms).slice(0, 12)
  }

  remove(keyword: string): void {
    const key = keyword.trim().toLowerCase()
    this.terms = this.terms.filter((value: string) => value.toLowerCase() !== key)
  }

  clear(): void {
    this.terms = []
  }
}
