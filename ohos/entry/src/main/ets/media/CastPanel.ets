import { pressLight } from '../core/TouchLight'
import { rcp } from '@kit.RemoteCommunicationKit'
import { socket } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { Renderer, receiverURL, xmlEscape, parseDevice } from './CastProtocol'

const PROBE = 'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\n' +
  'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n'

async function callDevice(endpoint: string, address: string, header: string = '', body: string = ''): Promise<string> {
  if (!receiverURL(endpoint, address)) {
    throw new Error('设备地址无效')
  }
  const session = rcp.createSession({ requestConfiguration: {
    proxy: 'no-proxy', transfer: { autoRedirect: false, timeout: { connectMs: 3000, transferMs: 6500 } }
  } })
  try {
    const request = header.length === 0 ? new rcp.Request(endpoint, 'GET') :
      new rcp.Request(endpoint, 'POST', { 'Content-Type': 'text/xml; charset="utf-8"', 'SOAPACTION': header }, body)
    const storage = new Uint8Array(256 * 1024)
    let used = 0
    request.destination = (chunk: ArrayBuffer) => {
      if (used + chunk.byteLength > storage.length) {
        session.cancel()
        return
      }
      storage.set(new Uint8Array(chunk), used)
      used += chunk.byteLength
    }
    const response = await session.fetch(request)
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw new Error('设备没有接受请求')
    }
    return util.TextDecoder.create('utf-8').decodeToString(storage.subarray(0, used))
  } finally {
    session.close()
  }
}

async function action(device: Renderer, command: string, args: string = ''): Promise<void> {
  const envelope = '<?xml version="1.0" encoding="utf-8"?>' +
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" ' +
    's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>' +
    '<u:' + command + ' xmlns:u="' + device.service + '"><InstanceID>0</InstanceID>' +
    args + '</u:' + command + '></s:Body></s:Envelope>'
  await callDevice(device.control, device.host, '"' + device.service + '#' + command + '"', envelope)
}

@Component
export struct CastPanel {
  @Prop source: string
  onPlaying: () => void = () => {}
  @State private devices: Renderer[] = []
  @State private scanning: boolean = false
  @State private scanFailed: boolean = false
  @Link selected: Renderer | undefined
  @State private message: string = ''
  @State private problem: boolean = false
  @State private busy: boolean = false
  private listeners?: socket.UDPSocket
  private revision: number = 0
  private alarm: number = -1

  aboutToAppear(): void {
    this.discover()
  }

  aboutToDisappear(): void {
    this.revision++
    this.closeSocket()
  }

  private closeSocket(): void {
    clearTimeout(this.alarm)
    if (this.listeners !== undefined) {
      this.listeners.close().catch(() => {})
      this.listeners = undefined
    }
    this.scanning = false
  }

  private async discover(): Promise<void> {
    this.closeSocket()
    const epoch = ++this.revision
    this.devices = []
    this.scanning = true
    this.scanFailed = false
    const visited = new Set<string>()
    try {
      const udp = socket.constructUDPSocketInstance()
      this.listeners = udp
      udp.on('message', (info: socket.SocketMessageInfo) => {
        const sender = info.remoteInfo.address
        if (epoch !== this.revision || info.message.byteLength > 8192 || visited.size >= 16) {
          return
        }
        const data = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(info.message))
        const result = new RegExp('(?:^|\\n)location:[ \\t]*([^\\r\\n]+)', 'i').exec(data)
        if (!result) {
          return
        }
        const endpoint = result[1].trim()
        if (!receiverURL(endpoint, sender) || visited.has(endpoint)) {
          return
        }
        visited.add(endpoint)
        callDevice(endpoint, sender).then((xml: string) => {
          const device = parseDevice(xml, endpoint, sender)
          if (device !== undefined && epoch === this.revision &&
            !this.devices.some((d: Renderer) => d.control === device.control)) {
            this.devices.push(device)
          }
        }).catch(() => {})
      })
      await udp.bind({ address: '0.0.0.0', port: 0, family: 1 })
      await udp.send({ address: { address: '239.255.255.250', port: 1900, family: 1 }, data: PROBE })
      if (epoch === this.revision) {
        this.alarm = setTimeout(() => { this.closeSocket() }, 3500)
      }
    } catch (_) {
      if (epoch === this.revision) {
        this.closeSocket()
        this.scanFailed = true
      }
    }
  }

  private async playTo(device: Renderer, source: string): Promise<void> {
    if (this.busy || source !== this.source || !new RegExp('^https?://[^/@\\s]+(?:/|$)', 'i').test(source)) {
      this.problem = true
      this.message = '请选择可直接播放的网络地址'
      return
    }
    this.busy = true
    this.problem = false
    this.message = '正在连接 ' + device.name
    const epoch = this.revision
    try {
      await action(device, 'SetAVTransportURI', '<CurrentURI>' + xmlEscape(source) +
        '</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>')
      if (epoch === this.revision) {
        this.selected = device
        await action(device, 'Play', '<Speed>1</Speed>')
        if (epoch === this.revision) {
          this.onPlaying()
          this.message = '已发送播放请求'
        }
      }
    } catch (_) {
      this.problem = true
      this.message = '投屏失败，请确认设备支持该格式并能访问此链接'
    } finally {
      this.busy = false
    }
  }

  private confirm(device: Renderer): void {
    const target = this.source
    const epoch = this.revision
    this.getUIContext().showAlertDialog({
      title: '投屏到 ' + device.name + '？',
      message: '接收设备地址为 ' + device.host +
        '。将发送完整播放链接，可能包含临时访问凭据。请仅选择自己信任的设备。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '发送并播放', action: () => { if (epoch === this.revision) { this.playTo(device, target) } } }
    })
  }

  private async control(command: string): Promise<void> {
    if (this.selected === undefined || this.busy) {
      return
    }
    this.busy = true
    this.problem = false
    this.message = command === 'Stop' ? '正在停止投屏' : (command === 'Pause' ? '正在暂停' : '正在继续播放')
    try {
      await action(this.selected, command, command === 'Play' ? '<Speed>1</Speed>' : '')
      this.message = command === 'Stop' ? '投屏已停止' : (command === 'Pause' ? '投屏已暂停' : '已继续播放')
      if (command === 'Stop') {
        this.selected = undefined
      }
    } catch (_) {
      this.problem = true
      this.message = '设备未响应，请检查连接后重试'
    } finally {
      this.busy = false
    }
  }

  // The controller may outlive the scan. Resend a URL only to a receiver
  // discovered again in this panel, using its current confirmation details.
  private currentReceiver(): Renderer | undefined {
    const active = this.selected
    if (!active) return undefined
    return this.devices.find((device: Renderer) => device.control === active.control &&
      device.host === active.host && device.name === active.name && device.service === active.service)
  }

  private available(): Renderer[] {
    const active = this.currentReceiver()
    return this.devices.filter((device: Renderer) => device.control !== active?.control)
  }

  @Builder
  private commandButton(command: string, label: string, icon: Resource) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 5 }) {
        SymbolGlyph(icon).fontSize(21).fontColor(['#A6C8FF'])
        Text(label).fontSize(14).fontColor(Color.White).maxLines(1)
      }
    }.attributeModifier(pressLight).layoutWeight(1).height(48).padding(0)
      .backgroundColor(Color.Transparent).enabled(!this.busy).accessibilityText(label + '投屏')
      .onClick(() => { this.control(command) })
  }

  @Builder
  private currentDevice() {
    Column() {
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.waveform_tv')).fontSize(24).fontColor(['#86B2FF'])
        Column({ space: 2 }) {
          Text(this.selected?.name ?? '').fontSize(16).fontWeight(FontWeight.Medium).fontColor(Color.White)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.selected?.host ?? '').fontSize(13).fontColor('#AAFFFFFF')
        }.layoutWeight(1).alignItems(HorizontalAlign.Start).accessibilityGroup(true)
        if (this.currentReceiver()) {
          Button('重投').attributeModifier(pressLight).height(44).padding({ left: 10, right: 10 })
            .fontSize(14).fontColor('#A6C8FF').backgroundColor(Color.Transparent).enabled(!this.busy)
            .accessibilityText('重新投屏到当前设备')
            .onClick(() => {
              const device = this.currentReceiver()
              if (device) this.confirm(device)
            })
        }
      }.width('100%').constraintSize({ minHeight: 72 }).padding({ left: 16, right: 6, top: 8, bottom: 8 })
      Divider().color('#24FFFFFF').strokeWidth(0.5).padding({ left: 16, right: 16 })
      Row() {
        this.commandButton('Pause', '暂停', $r('sys.symbol.pause_circle'))
        this.commandButton('Play', '继续', $r('sys.symbol.play_circle'))
        this.commandButton('Stop', '停止', $r('sys.symbol.stop_circle'))
      }.width('100%')
    }.width('100%').borderRadius(16).clip(true).backgroundColor('#2B2B2E')
  }

  @Builder
  private feedback() {
    Row({ space: 8 }) {
      if (this.busy) {
        LoadingProgress().width(18).height(18).color('#86B2FF')
      } else {
        SymbolGlyph(this.problem ? $r('sys.symbol.exclamationmark_circle') : $r('sys.symbol.checkmark_circle'))
          .fontSize(18).fontColor([this.problem ? '#FFB4AA' : '#86B2FF'])
      }
      Text(this.message).fontSize(14).fontColor(this.problem ? Color.White : '#AAFFFFFF')
        .layoutWeight(1).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%').padding({ left: 8, right: 8 }).accessibilityGroup(true)
  }

  @Builder
  private scanAction() {
    if (this.scanning) {
      LoadingProgress().width(20).height(20).color('#86B2FF').margin(12)
        .accessibilityText('正在搜索设备')
    } else if (this.scanFailed) {
      Button('重试').attributeModifier(pressLight).height(44).padding({ left: 10, right: 10 })
        .backgroundColor(Color.Transparent).fontSize(14).fontColor('#A6C8FF')
        .enabled(!this.busy).onClick(() => { this.discover() })
    } else {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(21).fontColor(['#A6C8FF'])
      }.attributeModifier(pressLight).width(44).height(44).backgroundColor(Color.Transparent)
        .accessibilityText('重新搜索设备').enabled(!this.busy).onClick(() => { this.discover() })
    }
  }

  @Builder
  private discovery() {
    if (this.available().length === 0) {
      Row({ space: 10 }) {
        SymbolGlyph(this.scanFailed ? $r('sys.symbol.exclamationmark_circle') : $r('sys.symbol.wifi'))
          .fontSize(22).fontColor([this.scanFailed ? '#FFB4AA' : '#86B2FF'])
        Column({ space: 4 }) {
          Text(this.scanning ? '正在搜索设备' : this.scanFailed ? '搜索失败' :
            this.selected ? '未发现其他设备' : '未发现设备').fontSize(16).fontColor(Color.White)
          if (!this.selected || this.scanFailed) {
            Text('请开启接收设备的 DLNA 功能，并连接同一 Wi-Fi')
              .fontSize(13).fontColor('#AAFFFFFF')
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        this.scanAction()
      }.width('100%').padding({ left: 16, right: 6, top: 12, bottom: 12 })
        .backgroundColor('#242427').borderRadius(16)
    } else {
      Column() {
        Row() {
          Text(this.selected ? '其他设备' : '可用设备').fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor('#AAFFFFFF').layoutWeight(1)
          this.scanAction()
        }.width('100%').padding({ left: 12 })
        Column() {
          ForEach(this.available(), (device: Renderer, index: number) => {
            if (index > 0) {
              Divider().color('#24FFFFFF').strokeWidth(0.5).padding({ left: 52, right: 16 })
            }
            Button({ type: ButtonType.Normal }) {
              Row({ space: 12 }) {
                SymbolGlyph($r('sys.symbol.display')).fontSize(24).fontColor(['#86B2FF'])
                Column({ space: 2 }) {
                  Text(device.name).fontSize(16).fontColor(Color.White).maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(device.host).fontSize(13).fontColor('#AAFFFFFF')
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor(['#AAFFFFFF'])
              }.width('100%').padding({ left: 16, right: 16, top: 10, bottom: 10 })
            }.attributeModifier(pressLight).width('100%').constraintSize({ minHeight: 72 })
              .padding(0).backgroundColor(Color.Transparent).enabled(!this.busy)
              .accessibilityText('投屏到 ' + device.name + '，' + device.host).onClick(() => { this.confirm(device) })
          })
        }.width('100%').borderRadius(16).clip(true).backgroundColor('#242427')
      }.width('100%')
    }
  }

  build() {
    Column({ space: 10 }) {
      if (this.selected) { this.currentDevice() }
      if (this.message) { this.feedback() }
      this.discovery()
    }.width('100%').alignItems(HorizontalAlign.Start)
  }
}
