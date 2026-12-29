export interface DriveFile {
  name: string
  id: string
  folder: boolean
  bytes: number
  download: string
  grant?: string
}
export function filterFiles(files: DriveFile[], query: string, bySize: boolean, reverse: boolean): DriveFile[] {
  const word = query.toLowerCase().trim()
  return files.filter((f: DriveFile) => f.name.toLowerCase().includes(word)).sort((a: DriveFile, b: DriveFile) => {
    if (a.folder !== b.folder) return a.folder ? -1 : 1
    const order = bySize && a.bytes !== b.bytes ? a.bytes - b.bytes : a.name.localeCompare(b.name)
    return reverse ? -order : order
  })
}
export interface RepoRoute {
  base: string
  root: string
  ref: string
  release: boolean
}
export function githubRoute(url: string): RepoRoute {
  const match = /^https?:\/\/(?:www\.)?github\.com\/([a-z0-9-]+)\/([a-z0-9_.-]+)([^?#]*)/i.exec(url)
  if (!match || /^\.{1,2}$/.test(match[2])) throw new Error('请输入 GitHub 仓库或发行版地址')
  const base = 'https://api.github.com/repos/' + match[1] + '/' + match[2].replace(/\.git$/, '')
  const parts = match[3].split('/').filter((part: string) => part.length > 0)
  const release = parts[0] === 'releases'
  if (release) {
    const tag = parts[1] === 'tag' && parts[2] ? 'tags/' + parts.slice(2).join('/') : 'latest'
    return { base, root: tag, ref: '', release }
  }
  if (parts.length > 0 && parts[0] !== 'tree' && parts[0] !== 'blob') throw new Error('请使用文件目录、文件或发行版地址')
  return { base, root: parts.slice(2).map((p: string) => decodeURIComponent(p)).join('/'),
    ref: decodeURIComponent(parts[1] ?? ''), release }
}
