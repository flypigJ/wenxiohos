// AGPL-3.0-only. Adapted from player_page.dart, playback.dart and playlist_order.dart.
const OLD_RATES: number[] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
export const FIXED_RATES: number[] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3]
export const PLAYER_RATES: number[] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 3.5, 4]

export function preferredRate(value: number, legacyIndex: number, precise: boolean): number {
  if ((precise ? PLAYER_RATES : FIXED_RATES).includes(value)) return value
  return OLD_RATES[legacyIndex] ?? 1
}

export function boostDefaults(precise: boolean): number[] {
  return precise ? [1.25, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3, 3.25, 3.5, 3.75, 4] :
    [1.25, 1.5, 1.75, 2, 3]
}

// Native commands can complete after the next movement or finger release.
// Only the latest desired rate is submitted once the previous write completes.
export class RateQueue {
  private pending: number = 0
  private desired: number = 1
  applied: number = 1

  request(rate: number): number {
    this.desired = rate
    if (this.pending || this.applied === rate) return 0
    this.pending = rate
    return rate
  }

  waitingFor(rate: number): boolean {
    return rate > 0 && this.pending === rate
  }

  acknowledge(rate: number): number {
    if (!this.waitingFor(rate)) return 0
    this.applied = rate
    this.pending = 0
    return this.request(this.desired)
  }

  reset(rate: number = 1): void {
    this.pending = 0
    this.desired = rate
    this.applied = rate
  }
}

export class BoostControl {
  active: boolean = false
  locked: boolean = false
  rate: number = 0
  private rates: number[] = []
  private horizontal: number = 0
  private verticalX: number = 0
  private verticalY: number = 0
  private lastX: number = 0
  private lastY: number = 0
  private direction: number = 0
  private precise: boolean = true

  private anchor(x: number, y: number): void {
    this.horizontal = this.verticalX = this.lastX = x
    this.verticalY = this.lastY = y
    this.direction = 0
    const choices: number[] = []
    for (let offset = -6; offset <= 6; offset++) {
      const next = Math.min(this.precise ? 4 : 3, Math.max(1.25, this.rate + offset * 0.5))
      if (!choices.includes(next) && (this.precise || FIXED_RATES.includes(next))) choices.push(next)
    }
    this.rates = choices
  }

  begin(x: number, y: number, initial: number, precise: boolean): void {
    this.active = true
    this.precise = precise
    if (!this.locked) this.rate = boostDefaults(precise).includes(initial) ? initial : 2
    this.anchor(x, y)
  }

  visibleSteps(): number[] {
    const start = Math.max(0, Math.min(this.rates.indexOf(this.rate) - 2, this.rates.length - 5))
    return this.rates.slice(start, start + 5)
  }

  move(x: number, y: number): string {
    if (!this.active || !Number.isFinite(x) || !Number.isFinite(y)) return ''
    const dx = x - this.lastX
    const dy = y - this.lastY
    this.lastX = x
    this.lastY = y
    if (Math.abs(dx) > Math.abs(dy)) {
      this.verticalX = x
      this.verticalY = y
    }
    const vertical = y - this.verticalY
    if (Math.abs(vertical) > Math.abs(x - this.verticalX)) {
      this.horizontal = x
      this.direction = 0
      if (Math.abs(vertical) < 48) return ''
      if (vertical > 0) {
        this.reset()
        return 'cancel'
      }
      const wasLocked = this.locked
      this.locked = true
      this.anchor(x, y)
      return wasLocked ? '' : 'lock'
    }
    if (!dx) return ''
    const direction = Math.sign(dx)
    if (this.direction !== direction) {
      this.direction = direction
      this.horizontal = x - dx
    }
    const steps = Math.trunc((x - this.horizontal) / 24)
    this.horizontal += 24 * steps
    const last = this.rates.length - 1
    const index = Math.max(0, Math.min(last, this.rates.indexOf(this.rate) + steps))
    if ((!index && direction < 0) || (index === last && direction > 0)) this.horizontal = x
    const next = this.rates[index]
    if (next === this.rate) return ''
    this.rate = next
    return 'rate'
  }

  release(cancelled: boolean): void {
    if (!this.active) return
    this.active = false
    if (cancelled || !this.locked) this.reset()
  }

  reset(): void {
    this.active = false
    this.locked = false
    this.rate = 0
  }
}

export function resumeAt(position: number, duration: number): number {
  if (!Number.isFinite(position) || !Number.isFinite(duration) || duration <= 0 || position < 5000) return 0
  const tail = Math.max(5, Math.min(30, Math.floor(duration / 1000) * 0.02))
  return Math.floor((duration - position) / 1000) <= tail ? 0 : Math.floor(position)
}

function chineseIndex(value: string): number {
  const digits = '零一二三四五六七八九'
  let sum = 0
  let unit = 0
  for (const char of value.replace(/两/g, '二').replace(/〇/g, '零')) {
    const number = digits.indexOf(char)
    if (number >= 0) unit = unit * 10 + number
    else {
      sum += (unit || 1) * (char === '十' ? 10 : char === '百' ? 100 : 1000)
      unit = 0
    }
  }
  return sum + unit
}

function parts(name: string): string[] {
  const key = name.toLowerCase().replace(/第\s*([零〇一二两三四五六七八九十百千]+)\s*([集话章期部季])/g,
    (_match: string, index: string, suffix: string) => '第' + chineseIndex(index) + suffix)
  return key.match(/\d+|\D+/g) ?? []
}

function compareParts(a: string[], b: string[]): number {
  for (let i = 0; i < Math.min(a.length, b.length); i++) {
    const left = a[i].replace(/^0+(?=\d)/, '')
    const right = b[i].replace(/^0+(?=\d)/, '')
    if (left === right) continue
    if (/^\d/.test(left) && /^\d/.test(right)) {
      return left.length !== right.length ? left.length - right.length : left < right ? -1 : 1
    }
    const compared = left.localeCompare(right)
    if (compared) return compared
  }
  return a.length - b.length
}

// Search changes the visible list only. Previous/next always use the full order.
export function orderedEpisodes(titles: string[], order: number): number[] {
  const indexes = titles.map((_name: string, index: number) => index)
  if (!order) return indexes
  const keys = titles.map((name: string) => parts(name))
  return indexes.sort((left: number, right: number) => {
    const diff = compareParts(keys[left], keys[right])
    return diff ? (order === 2 ? -diff : diff) : left - right
  })
}
