import { SearchHit, Source } from './Lookup'

export interface SearchJob {
  source: Source
  page: number
}

export interface SearchRow extends SearchHit {
  stamp: number
}

export function sourcesFor(rules: Source[], channel: number): Source[] {
  return rules.filter((rule: Source) => rule.kind === (channel === 0 ? 'disk' : 'magnet'))
}

export function searchTerm(value: string): string {
  const term = value.trim()
  if (!term || term.length > 120 || /[\u0000-\u001f\u007f]/.test(term)) return ''
  return term
}

function paged(source: Source): boolean {
  const req = source.search.request
  return req.path.includes('${page}') || (req.method === 'POST' &&
    JSON.stringify(req.body?.data ?? {}).includes('${page}'))
}

// Each source owns its cursor. A failed page stays retryable while other
// sources advance, and a late response cannot join a newer search.
export class SearchFlow {
  keyword: string = ''
  rows: SearchRow[] = []
  private stamp: number = 0
  private opened: Set<string> = new Set()
  private previous: Map<string, Set<string>> = new Map()
  private pending: Set<SearchJob> = new Set()
  private more: SearchJob[] = []
  private retry: SearchJob[] = []
  private scrolling: boolean = false
  private release: number = 0

  clear(): void {
    this.stamp++
    this.keyword = ''
    this.rows = []
    this.opened.clear()
    this.previous.clear()
    this.pending.clear()
    this.more = []
    this.retry = []
    this.scrolling = false
    this.release = 0
  }

  start(term: string, sources: Source[]): SearchJob[] {
    this.clear()
    this.keyword = searchTerm(term)
    if (!this.keyword) return []
    for (const source of sources) {
      if (this.previous.has(source.key)) continue
      this.previous.set(source.key, new Set<string>())
      this.more.push({ source, page: 1 })
    }
    return this.take(false)
  }

  take(retry: boolean): SearchJob[] {
    if (this.pending.size || this.rows.length >= 600) return []
    const jobs: SearchJob[] = (retry ? this.retry : this.more).map((job: SearchJob): SearchJob => {
      return { source: job.source, page: job.page }
    })
    if (retry) this.retry = []
    else this.more = []
    for (const job of jobs) this.pending.add(job)
    return jobs
  }

  stop(): void {
    this.pending.forEach((job: SearchJob) => { this.retry.push(job) })
    this.pending.clear()
    this.scrolling = false
    this.release = 0
  }

  failures(): string[] {
    return this.retry.map((job: SearchJob) => job.source.name)
  }

  canLoad(): boolean {
    return this.more.length > 0 && this.rows.length < 600 && this.pending.size === 0
  }

  receive(job: SearchJob, hits: SearchHit[], ok: boolean): boolean {
    if (!this.pending.delete(job)) return false
    if (!ok) {
      this.retry.push(job)
      return true
    }
    const source = job.source
    const seen = this.previous.get(source.key)
    if (!seen) return false
    let advanced = false
    for (const hit of hits) {
      if (this.rows.length >= 600) break
      if (seen.has(hit.link)) continue
      seen.add(hit.link)
      advanced = true
      if (this.opened.has(hit.link)) continue
      this.opened.add(hit.link)
      this.rows.push({ stamp: this.stamp, title: hit.title, info: hit.info, link: hit.link, pass: hit.pass, origin: hit.origin })
    }
    if (advanced && job.page < 10 && paged(source) && this.rows.length < 600) {
      this.more.push({ source, page: job.page + 1 })
    }
    return true
  }

  scroll(moving: boolean, now: number = Date.now()): void {
    this.scrolling = moving
    this.release = moving ? 0 : now + 100
  }

  canOpen(row: SearchRow, term: string, now: number = Date.now()): boolean {
    return !this.scrolling && now >= this.release && this.stamp === row.stamp &&
      this.keyword === searchTerm(term) && this.opened.has(row.link)
  }
}
