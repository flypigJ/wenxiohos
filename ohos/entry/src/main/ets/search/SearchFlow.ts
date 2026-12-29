import { SearchHit, Source, validSharePass } from './Lookup'
import { nativeShare, SEARCH_BATCH, SearchHealth } from './SearchProbe'

export interface SearchJob {
  source: Source
  page: number
}

export interface SearchRow extends SearchHit {
  stamp: number
  position: number
  batch: number
  native: boolean
  health: SearchHealth
  rank: number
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
  private batch: number = 0
  private positions: Map<string, number> = new Map()
  codeUpdates: number = 0
  private previous: Map<string, Set<string>> = new Map()
  private pending: Set<SearchJob> = new Set()
  private more: SearchJob[] = []
  private retry: SearchJob[] = []
  private scrolling: boolean = false
  private release: number = 0

  clear(): void {
    this.stamp++
    this.batch = 0
    this.keyword = ''
    this.rows = []
    this.positions.clear()
    this.codeUpdates = 0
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
    const first = this.rows.length
    for (const hit of hits) {
      if (!seen.has(hit.link)) {
        seen.add(hit.link)
        advanced = true
      }
      const existing = this.positions.get(hit.link)
      if (existing !== undefined) {
        const row = this.rows[existing]
        // Preserve the exact object held by an in-flight health probe.
        if (!row.pass && source.kind === 'disk' && validSharePass(hit.pass)) {
          row.pass = hit.pass
          this.codeUpdates++
        }
        continue
      }
      if (this.rows.length >= 600) continue
      const position = this.rows.length
      this.positions.set(hit.link, position)
      if ((position - first) % SEARCH_BATCH === 0) this.batch++
      this.rows.push({ stamp: this.stamp, title: hit.title, info: hit.info, link: hit.link,
        pass: source.kind === 'disk' && validSharePass(hit.pass) ? hit.pass : '', origin: hit.origin,
        position, batch: this.batch, native: source.kind === 'disk' && nativeShare(hit.link),
        health: SearchHealth.Unchecked, rank: 1 })
    }
    if (advanced && job.page < 10 && paged(source) && this.rows.length < 600) {
      this.more.push({ source, page: job.page + 1 })
    }
    return true
  }

  // Never insert a later result ahead of a previously published batch.
  ordered(prefer: boolean, count: number = this.rows.length): SearchRow[] {
    return this.rows.slice(0, count).sort((a: SearchRow, b: SearchRow): number => {
      if (a.batch !== b.batch) return a.batch - b.batch
      if (a.rank !== b.rank) return a.rank - b.rank
      if (prefer && a.native !== b.native) return a.native ? -1 : 1
      return a.position - b.position
    })
  }

  settle(row: SearchRow, health: SearchHealth, pinned: number): void {
    if (row.stamp !== this.stamp || row.health !== SearchHealth.Unchecked || this.rows[row.position] !== row) return
    const rank = row.position < pinned ? row.rank : health === SearchHealth.Valid ? 0 : health === SearchHealth.Invalid ? 2 : 1
    this.rows[row.position] = { stamp: row.stamp, title: row.title, info: row.info, link: row.link, pass: row.pass, origin: row.origin,
      position: row.position, batch: row.batch, native: row.native, health, rank }
  }

  scroll(moving: boolean, now: number = Date.now()): void {
    this.scrolling = moving
    this.release = moving ? 0 : now + 100
  }

  canOpen(row: SearchRow, term: string, now: number = Date.now()): boolean {
    return !this.scrolling && now >= this.release && this.stamp === row.stamp &&
      this.rows[row.position]?.health === row.health &&
      this.keyword === searchTerm(term) && this.positions.get(row.link) === row.position && this.rows[row.position].pass === row.pass
  }
}
