// Wire formats used by the upstream anonymous share clients. These public
// protocol constants are never used to protect user data or session secrets.
import { cryptoFramework as crypto } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'

function bytes(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text)
}

function hex(data: Uint8Array): string {
  let value = ''
  for (let i = 0; i < data.length; i++) value += data[i].toString(16).padStart(2, '0')
  return value
}

async function crypt(data: Uint8Array, key: string, iv: Uint8Array | undefined, encode: boolean): Promise<Uint8Array> {
  const sym = await crypto.createSymKeyGenerator('AES128').convertKey({ data: bytes(key) })
  const cipher = crypto.createCipher(iv ? 'AES128|CBC|PKCS7' : 'AES128|ECB|PKCS7')
  const params: crypto.IvParamsSpec | null = iv ? { algName: 'IvParamsSpec', iv: { data: iv } } : null
  await cipher.init(encode ? crypto.CryptoMode.ENCRYPT_MODE : crypto.CryptoMode.DECRYPT_MODE, sym, params)
  return (await cipher.doFinal({ data })).data
}

export async function recordField(value: string, plane: boolean): Promise<string> {
  return hex(await crypt(bytes(value), plane ? 'dingHao-disk-app' : 'lanZouY-disk-app', undefined, true))
}

export async function planeTime(): Promise<string> {
  return recordField(Date.now().toString(), true)
}

export async function packShare(text: string, mobile: boolean): Promise<string> {
  const iv = mobile ? crypto.createRandom().generateRandomSync(16).data : bytes('wNSOYIB1k1DjY5lA')
  const body = await crypt(bytes(text), mobile ? 'PVGDwmcvfs1uV3d1' : 'XFmi9GS2hzk98jGX', iv, true)
  const data = new Uint8Array(body.length + (mobile ? 16 : 0))
  if (mobile) data.set(iv)
  data.set(body, mobile ? 16 : 0)
  return new util.Base64Helper().encodeToStringSync(data)
}

export async function unpackShare(text: string, mobile: boolean): Promise<string> {
  const data = new util.Base64Helper().decodeSync(text.trim())
  const iv = mobile ? data.slice(0, 16) : bytes('wNSOYIB1k1DjY5lA')
  const body = await crypt(mobile ? data.slice(16) : data, mobile ? 'PVGDwmcvfs1uV3d1' : 'XFmi9GS2hzk98jGX', iv, false)
  return util.TextDecoder.create('utf-8').decodeToString(body)
}

export async function woHeader(key: string = 'ShareFileDetail', channel: string = '100002'): Promise<Record<string, Object>> {
  const time = Date.now()
  const seq = 100000 + Math.floor(Math.random() * 89999)
  const md = crypto.createMd('MD5')
  await md.update({ data: bytes(key + time + seq + channel) })
  return { 'key': key, 'resTime': time, 'reqSeq': seq, 'channel': channel,
    'sign': hex((await md.digest()).data), 'version': '' }
}

export async function woEnvelope(value: string, access: string, encode: boolean): Promise<string> {
  if (access.length < 16) throw new Error('请重新登录联通云盘')
  const base = new util.Base64Helper()
  const raw = encode ? bytes(value) : base.decodeSync(value)
  const result = await crypt(raw, access.slice(0, 16), bytes('wNSOYIB1k1DjY5lA'), encode)
  return encode ? base.encodeToStringSync(result) : util.TextDecoder.create('utf-8').decodeToString(result)
}
