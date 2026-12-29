import { pressLight } from '../core/TouchLight'
import { CloudPlayback } from './CloudPlayback'
import { privateSource, previewError } from './OnlineReader'
import { avSession } from '@kit.AVSessionKit'
import { saveFrame } from './Capture'
import { Renderer } from './CastProtocol'
import { CastPanel } from './CastPanel'
import { media } from '@kit.MediaKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { common, ApplicationStateChangeCallback } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { PiPWindow, window, LengthMetrics } from '@kit.ArkUI'
import { BusinessError } from '@kit.BasicServicesKit'
import { MediaItem, Caption, clock, extension, mimeOf, parseCaptions, captionAt } from './MediaFormat'
import { DocumentPreview, online, openOutside, readBytes, decodeBytes } from './Preview'

export { MediaItem }

interface Track {
  name: string
  index: number
}

const SPEEDS: media.PlaybackSpeed[] = [media.PlaybackSpeed.SPEED_FORWARD_0_50_X,
  media.PlaybackSpeed.SPEED_FORWARD_0_75_X, media.PlaybackSpeed.SPEED_FORWARD_1_00_X,
  media.PlaybackSpeed.SPEED_FORWARD_1_25_X, media.PlaybackSpeed.SPEED_FORWARD_1_50_X,
  media.PlaybackSpeed.SPEED_FORWARD_1_75_X, media.PlaybackSpeed.SPEED_FORWARD_2_00_X]
const SPEED_NAMES: string[] = ['0.5', '0.75', '1', '1.25', '1.5', '1.75', '2']

@Component
export struct MediaPanel {
  @Prop url: string
  @Prop title: string
  @Prop preview: boolean
  @Prop playlist: MediaItem[] = []
  headers: Record<string, string> = {}
  bytes: number = 0
  cloud: boolean = false
  onClose: () => void = () => {}
  @State private currentUrl: string = ''
  @State private currentTitle: string = ''
  @State private casting: Renderer | undefined = undefined
  @State private playing: boolean = false
  @State private ready: boolean = false
  @State private playhead: number = 0
  @State private duration: number = 0
  @State private error: string = ''
  @State private speed: number = 2
  @State private intro: number = 0
  @State private outro: number = 0
  @State private nap: number = 0
  @State private panel: string = ''
  @State private caption: string = ''
  @State private subtitleSize: number = 17
  @State private audioTracks: Track[] = []
  @State private subTracks: Track[] = []
  @State private zoom: number = 1
  @State private showControls: boolean = true
  @State private pipActive: boolean = false
  @State private isAudio: boolean = false
  @State private scrubbing: boolean = false
  private surface: XComponentController = new XComponentController()
  private player?: media.AVPlayer
  private stream?: CloudPlayback
  private session?: avSession.AVSession
  private capturing: boolean = false
  private pip?: PiPWindow.PiPController
  private file?: fs.File
  private prefs?: preferences.Preferences
  private activeWindow?: window.Window
  private captions: Caption[] = []
  private integratedSubtitles: boolean = true
  private generation: number = 0
  private gone: boolean = false
  private savedAt: number = 0
  private timer: number = -1
  private startZoom: number = 1
  private startTime: number = 0
  private resetSpeed: boolean = false
  private foreground: boolean = true
  private resumeOnShow: boolean = false
  private pipStarting: boolean = false
  private lifecycle: ApplicationStateChangeCallback = {
    onApplicationBackground: () => {
      this.foreground = false
      this.pauseHidden()
    },
    onApplicationForeground: () => {
      this.foreground = true
      this.resumeVisible()
    }
  }

  private hidden(): boolean {
    return !this.foreground && !this.pipActive && !this.pipStarting
  }

  private pauseHidden(): void {
    if (this.gone || !this.hidden()) return
    if (this.playing || (!this.ready && !this.error)) this.resumeOnShow = true
    this.stream?.suspend()
    this.keepOn(false)
    if (this.playing) this.player?.pause().catch(() => {})
  }

  private resumeVisible(): void {
    if (this.gone || this.hidden() || !this.resumeOnShow || this.error) return
    this.stream?.resume()
    if (!this.ready || this.playing || !this.player) return
    this.resumeOnShow = false
    this.playCurrent()
  }

  private playCurrent(): void {
    if (this.gone || this.hidden() || !this.player) return
    const serial = this.generation
    this.stream?.resume()
    this.player.play().catch(() => {
      if (serial !== this.generation) return
      this.stream?.suspend()
      this.tip('播放失败，请重试')
    })
  }

  aboutToAppear(): void {
    this.currentUrl = this.url
    this.currentTitle = this.title
    if (this.preview) {
      return
    }
    try { this.context().getApplicationContext().on('applicationStateChange', this.lifecycle) } catch {}
    try {
      this.prefs = preferences.getPreferencesSync(this.context(), { name: 'wenxi_media' })
      this.intro = Number(this.prefs.getSync('intro', 0))
      this.outro = Number(this.prefs.getSync('outro', 0))
      this.speed = Number(this.prefs.getSync('speed', 2))
    } catch (_) {}
    window.getLastWindow(this.context()).then((w: window.Window) => {
      if (!this.gone) {
        this.activeWindow = w
        this.keepOn(this.playing)
      }
    }).catch(() => {})
  }

  aboutToDisappear(): void {
    this.gone = true
    if (!this.preview) {
      try { this.context().getApplicationContext().off('applicationStateChange', this.lifecycle) } catch {}
    }
    this.generation++
    this.persist(this.playhead)
    this.keepOn(false)
    clearTimeout(this.timer)
    if (this.pip !== undefined) {
      this.pip.off('stateChange')
      this.pip.off('controlPanelActionEvent')
      if (this.pipActive) {
        this.pip.stopPiP().catch(() => {})
      }
    }
    this.release()
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private tip(text: string): void {
    if (!this.gone) {
      this.getUIContext().getPromptAction().showToast({ message: text })
    }
  }

  private keepOn(enabled: boolean): void {
    this.activeWindow?.setWindowKeepScreenOn(enabled).catch(() => {})
  }

  private protectedMedia(): boolean {
    return online(this.currentUrl) && privateSource(this.currentUrl, this.headers, this.cloud)
  }

  // A preference key must never contain address parameters or a user's playback token.
  private progressKey(): string {
    if (this.protectedMedia()) return 'private-media'
    const source = this.currentTitle + '|' + this.currentUrl.split('?')[0].split('#')[0]
    let hash: number = 0
    for (let i = 0; i < source.length; i++) {
      hash = (31 * hash + source.charCodeAt(i)) | 0
    }
    return 'p' + hash.toString()
  }

  private persist(value: number): void {
    if (this.preview || !this.ready || this.prefs === undefined) {
      return
    }
    try {
      if (!this.protectedMedia()) this.prefs.putSync(this.progressKey(), this.duration - value > 3000 ? value : 0)
      this.prefs.putSync('speed', this.speed)
      this.prefs.putSync('intro', this.intro)
      this.prefs.putSync('outro', this.outro)
      this.prefs.flush().catch(() => {})
    } catch (_) {}
  }

  private async captureFrame(): Promise<void> {
    if (this.capturing) {
      return
    }
    this.capturing = true
    try {
      if (await saveFrame(this.context(), this.currentUrl, this.playhead)) {
        this.tip('已保存当前附近的关键帧')
      }
    } catch (_) {
      this.tip('当前文件无法提取或保存画面')
    } finally {
      this.capturing = false
    }
  }

  private stepEpisode(step: number): void {
    const index = this.playlist.findIndex((item: MediaItem) => item.url === this.currentUrl)
    const next = this.playlist[index + step]
    if (index >= 0 && next !== undefined) {
      this.load(next.url, next.title)
    }
  }

  private async bindSession(serial: number): Promise<void> {
    let current: avSession.AVSession | undefined
    try {
      current = await avSession.createAVSession(this.context(), 'Wenxi', this.isAudio ? 'audio' : 'video')
      if (serial !== this.generation) {
        await current.destroy()
        return
      }
      current.on('play', () => {
        if (this.generation === serial && !this.playing) {
          this.toggle()
        }
      })
      current.on('pause', () => {
        if (this.generation === serial && this.playing) {
          this.toggle()
        }
      })
      current.on('seek', (ms: number) => {
        if (this.generation === serial) {
          this.seek(ms)
        }
      })
      if (this.playlist.length > 1) {
        current.on('playNext', () => {
          if (this.generation === serial) {
            this.stepEpisode(1)
          }
        })
        current.on('playPrevious', () => {
          if (this.generation === serial) {
            this.stepEpisode(-1)
          }
        })
      }
      await current.setAVMetadata({ assetId: this.progressKey(), title: this.currentTitle, duration: this.duration })
      await current.activate()
      if (serial !== this.generation) {
        await current.destroy()
        return
      }
      this.session = current
      this.syncSession()
    } catch (_) {
      await current?.destroy().catch(() => {})
    }
  }

  private syncSession(): void {
    this.session?.setAVPlaybackState({
      state: this.playing ? avSession.PlaybackState.PLAYBACK_STATE_PLAY : avSession.PlaybackState.PLAYBACK_STATE_PAUSE,
      speed: Number(SPEED_NAMES[this.speed]),
      position: { elapsedTime: Math.floor(this.playhead), updateTime: Date.now() }
    }).catch(() => {})
  }

  private async release(): Promise<void> {
    const previousSession = this.session
    this.session = undefined
    this.stream?.close()
    this.stream = undefined
    const old = this.player
    const handle = this.file
    this.player = undefined
    this.file = undefined
    if (previousSession !== undefined) {
      try { await previousSession.destroy() } catch (_) {}
    }
    if (old !== undefined) {
      try { await old.release() } catch (_) {}
    }
    if (handle !== undefined) {
      try { await fs.close(handle) } catch (_) {}
    }
  }

  private async load(path: string, name: string): Promise<void> {
    const serial = ++this.generation
    this.persist(this.playhead)
    this.ready = false
    this.playing = false
    this.keepOn(false)
    this.resumeOnShow = this.hidden()
    this.currentUrl = path
    this.currentTitle = name
    this.isAudio = mimeOf(extension(name, path)).startsWith('audio/')
    this.playhead = 0
    this.duration = 0
    this.zoom = 1
    this.savedAt = 0
    this.error = ''
    this.panel = ''
    this.caption = ''
    this.showControls = true
    this.captions = []
    this.audioTracks = []
    this.subTracks = []
    this.integratedSubtitles = true
    await this.release()
    if (serial !== this.generation) {
      return
    }
    try {
      const p = await media.createAVPlayer()
      if (serial !== this.generation) {
        await p.release()
        return
      }
      this.player = p
      p.on('error', (e: BusinessError) => {
        if (serial === this.generation) {
          if (!this.error) this.error = this.protectedMedia() ? '播放失败，请重新打开文件或检查媒体格式' :
            '无法播放，请检查链接和格式（' + e.code.toString() + '）'
          this.stream?.close()
          this.playing = false
          this.ready = false
          this.keepOn(false)
        }
      })
      p.on('stateChange', (state: media.AVPlayerState) => {
        if (serial === this.generation) {
          this.onState(p, state, serial).catch(() => {
            if (serial === this.generation) {
              if (!this.error) this.error = '无法准备媒体，请重试'
              this.stream?.close()
              this.playing = false
              this.ready = false
              this.keepOn(false)
            }
          })
        }
      })
      p.on('timeUpdate', (ms: number) => {
        if (serial !== this.generation || this.scrubbing || !this.ready) {
          return
        }
        this.playhead = Math.max(0, ms)
        if (this.captions.length > 0) {
          this.caption = captionAt(this.captions, ms)
        }
        if (Date.now() - this.savedAt > 10000) {
          this.persist(ms)
          this.savedAt = Date.now()
        }
        if (this.outro > 0 && this.duration > (this.intro + this.outro + 1) * 1000 &&
          ms >= this.duration - this.outro * 1000 && this.playing) {
          this.finish()
        }
      })
      p.on('seekDone', () => {
        if (serial === this.generation && p.state === 'paused') this.stream?.suspend()
      })
      p.on('subtitleUpdate', (item: media.SubtitleInfo) => {
        if (serial === this.generation && this.integratedSubtitles) {
          this.caption = item.text ?? ''
        }
      })
      if (online(path)) {
        if (this.protectedMedia()) {
          if (this.url !== path && (this.cloud || Object.keys(this.headers).length)) throw new Error('denied')
          const stream = new CloudPlayback(path, this.headers, this.bytes, extension(name, path), (reason: string) => {
            if (serial === this.generation) {
              this.error = reason
              this.ready = false
              this.playing = false
              this.keepOn(false)
            }
          })
          this.stream = stream
          if (this.hidden()) stream.suspend()
          await p.setMediaSource(stream.source())
        } else {
          p.url = path
        }
      } else {
        const handle = await fs.open(path, fs.OpenMode.READ_ONLY)
        if (serial !== this.generation) {
          await fs.close(handle)
          return
        }
        this.file = handle
        p.fdSrc = { fd: handle.fd }
      }
    } catch (error) {
      if (serial === this.generation) {
        this.stream?.close()
        if (!this.error) this.error = this.protectedMedia() ? previewError((error as Error).message) :
          '媒体无法打开，请检查文件或访问权限'
      }
    }
  }

  private async onState(p: media.AVPlayer, state: media.AVPlayerState, serial: number): Promise<void> {
    if (state === 'initialized') {
      if (!this.isAudio) {
        p.surfaceId = this.surface.getXComponentSurfaceId()
      }
      await p.prepare()
    } else if (state === 'prepared') {
      this.duration = Math.max(0, p.duration)
      this.ready = true
      const saved = this.protectedMedia() ? 0 : Number(this.prefs?.getSync(this.progressKey(), 0) ?? 0)
      const start = Math.max(this.intro * 1000, saved)
      if (start > 0 && start < this.duration - 2000) {
        this.seek(start)
      }
      this.readTracks(p, serial)
      this.bindSession(serial)
      if (this.hidden()) {
        this.resumeOnShow = true
        this.stream?.suspend()
      } else {
        this.resumeOnShow = false
        await p.play()
      }
    } else if (state === 'playing' || state === 'paused' || state === 'completed') {
      this.playing = state === 'playing'
      if (this.hidden() && this.playing) {
        this.pauseHidden()
        return
      }
      if (this.playing) {
        this.resumeOnShow = false
        this.stream?.resume()
      } else {
        this.stream?.suspend()
      }
      this.keepOn(this.playing)
      this.syncSession()
      if (this.playing && this.speed !== 2) {
        this.setRate(this.speed)
      }
      if (this.pipActive) {
        this.pip?.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
          this.playing ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE)
      }
      if (state === 'completed') {
        this.finish()
      } else if (state === 'paused') {
        this.persist(this.playhead)
        this.resumeVisible()
      }
    }
  }

  private async readTracks(p: media.AVPlayer, serial: number): Promise<void> {
    try {
      const tracks = await p.getTrackDescription()
      if (serial !== this.generation) {
        return
      }
      for (let info of tracks) {
        const type = Number(info[media.MediaDescriptionKey.MD_KEY_TRACK_TYPE])
        const index = Number(info[media.MediaDescriptionKey.MD_KEY_TRACK_INDEX])
        const language = String(info[media.MediaDescriptionKey.MD_KEY_LANGUAGE] ?? '')
        if (type === media.MediaType.MEDIA_TYPE_AUD) {
          this.audioTracks.push({ name: '音轨 ' + (this.audioTracks.length + 1).toString() + ' ' + language, index: index })
        } else if (type === media.MediaType.MEDIA_TYPE_SUBTITLE) {
          this.subTracks.push({ name: '字幕 ' + (this.subTracks.length + 1).toString() + ' ' + language, index: index })
        }
      }
    } catch (_) {}
  }

  private finish(): void {
    const index = this.playlist.findIndex((item: MediaItem) => item.url === this.currentUrl)
    this.playhead = 0
    this.persist(0)
    if (index >= 0 && index < this.playlist.length - 1) {
      const next = this.playlist[index + 1]
      this.load(next.url, next.title)
    } else if (this.playing) {
      this.playing = false
      this.player?.pause().catch(() => {})
      this.seek(0)
    }
  }

  private toggle(): void {
    if (!this.ready || !this.player || this.hidden()) return
    this.resumeOnShow = false
    if (this.playing) {
      const serial = this.generation
      this.stream?.suspend()
      this.player.pause().catch(() => {
        if (serial !== this.generation) return
        if (!this.hidden()) this.stream?.resume()
        this.tip('暂停失败')
      })
    } else this.playCurrent()
  }

  private seek(ms: number): void {
    if (this.duration > 0 && this.ready && !this.hidden()) {
      this.stream?.resume()
      this.playhead = Math.max(0, Math.min(this.duration, Math.floor(ms)))
      this.syncSession()
      try { this.player?.seek(this.playhead) } catch (_) { this.tip('当前媒体不支持跳转') }
    }
  }

  private setRate(i: number): void {
    if (this.player && this.ready && i < SPEEDS.length && i >= 0) {
      try {
        this.player.setSpeed(SPEEDS[i])
        this.syncSession()
      } catch (_) {
        this.tip('当前媒体不支持调速')
      }
    }
  }

  private async chooseSubtitle(): Promise<void> {
    const serial = this.generation
    try {
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['字幕|.srt,.vtt']
      const picked = await new picker.DocumentViewPicker(this.context()).select(options)
      if (picked.length > 0) {
        const bytes = await readBytes(picked[0], 2097153)
        if (serial !== this.generation) {
          return
        }
        if (bytes.length > 2097152) {
          this.tip('请选择 2 MiB 以内的字幕文件')
          return
        }
        const data = parseCaptions(decodeBytes(bytes))
        if (data.length === 0) {
          this.tip('未识别到有效的 SRT 或 WebVTT 字幕')
          return
        }
        this.integratedSubtitles = false
        this.captions = data
        this.caption = captionAt(this.captions, this.playhead)
        this.panel = ''
      }
    } catch (_) {
      this.tip('未载入字幕文件')
    }
  }

  private async pictureInPicture(): Promise<void> {
    try {
      if (!PiPWindow.isPiPEnabled() || this.isAudio) {
        this.tip('当前设备或媒体不支持画中画')
        return
      }
      if (this.pip === undefined) {
        const instance = await PiPWindow.create({
          context: this.context(), componentController: this.surface,
          templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
          contentWidth: this.player?.width || 1280, contentHeight: this.player?.height || 720
        })
        if (this.gone) {
          return
        }
        this.pip = instance
        instance.on('stateChange', (state: PiPWindow.PiPState) => {
          this.pipStarting = state === PiPWindow.PiPState.ABOUT_TO_START
          this.pipActive = state === PiPWindow.PiPState.STARTED
          if (state === PiPWindow.PiPState.STOPPED) this.pauseHidden()
        })
        instance.on('controlPanelActionEvent', (action: PiPWindow.PiPActionEventType) => {
          if (action === 'playbackStateChanged') {
            this.toggle()
          } else if (action === 'fastForward' || action === 'fastBackward') {
            this.seek(this.playhead + (action === 'fastForward' ? 15000 : -15000))
          }
        })
      }
      if (this.pipActive) {
        await this.pip.stopPiP()
      } else {
        this.pipStarting = true
        await this.pip.startPiP()
      }
    } catch (_) {
      this.pipStarting = false
      this.pauseHidden()
      this.tip('画中画切换失败，请检查系统权限')
    }
  }

  private schedule(minutes: number): void {
    clearTimeout(this.timer)
    this.nap = minutes
    if (minutes > 0) {
      this.timer = setTimeout(() => {
        if (this.playing) {
          this.toggle()
        }
        this.nap = 0
      }, minutes * 60000)
    }
    this.tip(minutes > 0 ? minutes.toString() + ' 分钟后暂停' : '定时已关闭')
  }

  private flip(name: string): void {
    this.panel = this.panel === name ? '' : name
  }

  @Builder
  private chip(label: string, selected: boolean, action: () => void) {
    Button(label).attributeModifier(pressLight).backgroundColor(selected ? '#0A59F7' : '#38383C').fontColor(Color.White)
      .height(36).fontSize(14).padding({ left: 15, right: 15 }).onClick(action)
  }

  @Builder
  private icon(label: string, glyph: Resource, selected: boolean, action: () => void) {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(glyph).fontSize(22).fontColor([Color.White])
    }.attributeModifier(pressLight).width(40).height(40).accessibilityText(label)
      .backgroundColor(selected ? '#0A59F7' : Color.Transparent).onClick(action)
  }

  @Builder
  private bar() {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        Text(clock(this.playhead)).fontSize(12).fontColor('#D6DDEA')
        Slider({ value: this.playhead, min: 0, max: Math.max(1, this.duration), step: 1 }).layoutWeight(1)
          .selectedColor('#82A8FF').trackColor('#415172').blockColor('#FFFFFF').blockSize({ width: 14, height: 14 })
          .enabled(this.duration > 0 && this.ready)
          .onChange((value: number, mode: SliderChangeMode) => {
            this.scrubbing = mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving
            this.playhead = value
            if (!this.scrubbing) {
              this.seek(value)
            }
          })
        Text(clock(this.duration)).fontSize(12).fontColor('#D6DDEA')
      }.width('100%')
      Row({ space: 10 }) {
        this.icon('后退 10 秒', $r('sys.symbol.gobackward_10'), false, () => this.seek(this.playhead - 10000))
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(this.playing ? $r('sys.symbol.pause') : $r('sys.symbol.play_fill')).fontSize(24).fontColor([Color.Black])
        }.attributeModifier(pressLight).height(52).width(52).backgroundColor(Color.White).accessibilityText(this.playing ? '暂停' : '播放')
          .onClick(() => this.toggle())
        this.icon('前进 10 秒', $r('sys.symbol.goforward_10'), false, () => this.seek(this.playhead + 10000))
      }.width('100%').justifyContent(FlexAlign.Center).enabled(this.ready)
      Scroll() {
        Row({ space: 10 }) {
          this.chip(SPEED_NAMES[this.speed] + '×', this.panel === '速度', () => this.flip('速度'))
          if (this.playlist.length > 1) {
            this.icon('选集', $r('sys.symbol.list_bullet'), this.panel === '选集', () => this.flip('选集'))
          }
          this.icon('音轨与字幕', $r('sys.symbol.speaker_wave_2'), this.panel === '字幕', () => this.flip('字幕'))
          if (online(this.currentUrl) && !this.protectedMedia()) {
            this.icon('投屏', $r('sys.symbol.waveform_tv'), this.panel === '投屏', () => this.flip('投屏'))
          }
          this.icon('设置', $r('sys.symbol.gearshape'), this.panel === '设置', () => this.flip('设置'))
          if (!this.isAudio && this.ready) {
            if (!online(this.currentUrl)) {
              this.icon('截图', $r('sys.symbol.camera'), false, () => { this.captureFrame() })
            }
            this.icon(this.pipActive ? '回到应用' : '画中画', $r('sys.symbol.rectangle_on_rectangle'), this.pipActive, () => { this.pictureInPicture() })
          }
        }
      }.scrollable(ScrollDirection.Horizontal).align(Alignment.Center).width('100%').scrollBar(BarState.Off)
    }.padding({ top: 8, left: 12, right: 12, bottom: 12 }).backgroundColor('#0E1522')
  }

  @Builder
  private options() {
    Scroll() {
      Column({ space: 14 }) {
        if (this.panel === '选集') {
          ForEach(this.playlist, (item: MediaItem) => {
            Text(item.title).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor(item.url === this.currentUrl ? '#90B4FF' : Color.White).fontSize(16)
              .width('100%').padding(6).onClick(() => { this.load(item.url, item.title) })
          })
        } else if (this.panel === '投屏' && !this.protectedMedia()) {
          CastPanel({ source: this.currentUrl, selected: this.$casting, onPlaying: () => {
            if (this.playing) {
              this.toggle()
            }
          } })
        } else if (this.panel === '速度') {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(SPEED_NAMES, (name: string, i: number) => {
              this.chip(name + '×', this.speed === i, () => {
                this.speed = i
                this.setRate(i)
                this.panel = ''
              })
            })
          }
        } else if (this.panel === '设置') {
          ForEach(['片头', '片尾'], (label: string, i: number) => {
            Row() {
              Text('跳过' + label).layoutWeight(1).fontColor('#DDDFE6')
              this.chip('−', false, () => {
                if (i === 0) {
                  this.intro = Math.max(0, this.intro - 5)
                } else {
                  this.outro = Math.max(0, this.outro - 5)
                }
              })
              Text((i === 0 ? this.intro : this.outro).toString() + ' 秒')
                .fontColor(Color.White).textAlign(TextAlign.Center).width(80)
              this.chip('+', false, () => {
                if (i === 0) {
                  this.intro = Math.min(600, this.intro + 5)
                } else {
                  this.outro = Math.min(600, this.outro + 5)
                }
              })
            }.width('100%')
          })
          Text('定时暂停').fontColor('#DDDFE6')
          Row({ space: 8 }) {
            ForEach([0, 15, 30, 60], (v: number) => {
              this.chip(v === 0 ? '关闭' : v.toString() + ' 分', this.nap === v, () => this.schedule(v))
            })
          }
          Text('双击暂停或继续，长按 2 倍速，左右滑动跳转，双指缩放画面。')
            .fontSize(13).fontColor('#AEBED6').width('100%')
        } else if (this.panel === '字幕') {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(this.audioTracks, (t: Track) => {
              this.chip(t.name, false, () => {
                this.player?.selectTrack(t.index).catch(() => this.tip('音轨切换失败'))
              })
            })
            ForEach(this.subTracks, (t: Track) => {
              this.chip(t.name, false, () => {
                this.captions = []
                this.integratedSubtitles = true
                this.player?.selectTrack(t.index).catch(() => this.tip('字幕切换失败'))
              })
            })
            this.chip('打开 SRT / VTT', true, () => { this.chooseSubtitle() })
            this.chip('关闭字幕', false, () => {
              this.integratedSubtitles = false
              this.captions = []
              this.caption = ''
            })
          }
          Row() {
            Text('字号').fontColor(Color.White)
            Slider({ min: 12, max: 36, value: this.subtitleSize, step: 1 }).layoutWeight(1)
              .onChange((n: number) => { this.subtitleSize = n })
            Text(this.subtitleSize.toString()).fontColor(Color.White)
          }
        }
      }.padding(16).width('100%').alignItems(HorizontalAlign.Start)
    }.constraintSize({ maxHeight: '32%' }).width('100%').backgroundColor('#131E30')
  }

  @Builder
  private screen() {
    Stack() {
      XComponent({ type: XComponentType.SURFACE, id: 'wenxi-screen', controller: this.surface })
        .height('100%').width('100%').scale({ x: this.zoom, y: this.zoom })
        .onLoad(() => { this.load(this.url, this.title) })
      if (this.isAudio && this.ready) {
        Text(this.currentTitle).fontSize(24).fontWeight(FontWeight.Bold).textAlign(TextAlign.Center)
          .fontColor('#DAE6FF').maxLines(3).padding(20)
      }
      if (this.caption.length > 0) {
        Column() {
          Text(this.caption).fontColor(Color.White).fontSize(this.subtitleSize).padding(5)
            .backgroundColor('#99000000').textAlign(TextAlign.Center)
            .margin({ bottom: 20 })
        }.width('100%').height('100%').justifyContent(FlexAlign.End)
      }
      if (this.error.length > 0) {
        Column({ space: 16 }) {
          Text(this.error).fontColor(Color.White).fontSize(16).textAlign(TextAlign.Center)
          this.chip('重试', true, () => { this.load(this.currentUrl, this.currentTitle) })
        }.padding(15)
      } else if (!this.ready) {
        LoadingProgress().color('#97B9FF').width(44).height(44)
      }
    }.layoutWeight(1).width('100%').backgroundColor(Color.Black).clip(true)
    .gesture(GestureGroup(GestureMode.Exclusive,
      PinchGesture().onActionStart(() => { this.startZoom = this.zoom })
        .onActionUpdate((event: GestureEvent) => {
          this.zoom = Math.max(1, Math.min(4, event.scale * this.startZoom))
        }),
      PanGesture({ direction: PanDirection.Horizontal }).onActionStart(() => {
        this.startTime = this.playhead
        this.scrubbing = true
      }).onActionUpdate((event: GestureEvent) => {
        this.playhead = Math.max(0, Math.min(this.duration, this.startTime + event.offsetX * 300))
      }).onActionEnd(() => {
        this.scrubbing = false
        this.seek(this.playhead)
      }).onActionCancel(() => { this.scrubbing = false }),
      LongPressGesture({ duration: 400 }).onAction(() => {
        this.resetSpeed = true
        this.setRate(6)
      }).onActionEnd(() => {
        this.resetSpeed = false
        this.setRate(this.speed)
      }).onActionCancel(() => {
        if (this.resetSpeed) {
          this.setRate(this.speed)
          this.resetSpeed = false
        }
      }),
      TapGesture({ count: 2 }).onAction(() => { this.toggle() }),
      TapGesture().onAction(() => {
        if (this.panel.length > 0) {
          this.panel = ''
        } else {
          this.showControls = !this.showControls
        }
      })
    ))
  }

  build() {
    if (this.preview) {
      DocumentPreview({ title: this.title, url: this.url, headers: this.headers, bytes: this.bytes, cloud: this.cloud,
        onClose: this.onClose })
    } else {
      Column() {
        if (this.showControls || this.error.length > 0) {
          Row({ space: 10 }) {
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph($r('sys.symbol.chevron_left')).fontColor([Color.White]).fontSize(20)
            }.attributeModifier(pressLight).backgroundColor('#6638383C').width(40).height(40).accessibilityText('返回').onClick(() => this.onClose())
            Text(this.currentTitle).layoutWeight(1).fontSize(15).fontWeight(FontWeight.Medium)
              .fontColor(Color.White).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            if (!this.protectedMedia()) {
              this.icon('外部播放', $r('sys.symbol.share'), false, () => {
                openOutside(this.context(), this.currentUrl, mimeOf(extension(this.currentTitle, this.currentUrl)))
                  .then(() => { if (this.playing) this.toggle() })
                  .catch(() => this.tip('没有可打开该地址的播放器'))
              })
            }
          }.width('100%').padding(12)
        }
        this.screen()
        if (this.showControls || this.error.length > 0) {
          if (this.panel.length > 0) {
            this.options()
          }
          this.bar()
        }
      }.width('100%').height('100%').backgroundColor('#0E1522')
    }
  }
}
