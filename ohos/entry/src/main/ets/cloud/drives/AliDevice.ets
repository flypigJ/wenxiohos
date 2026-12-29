import { cryptoFramework as crypto } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'
import { getPublicKey, hashes, signAsync, utils } from './vendor/secp256k1'

export interface DeviceProof {
  publicKey: string
  signature: string
}

function hex(data: Uint8Array): string {
  let text = ''
  for (let i = 0; i < data.length; i++) text += data[i].toString(16).padStart(2, '0')
  return text
}

async function hmac(key: Uint8Array, message: Uint8Array): Promise<Uint8Array> {
  const sym = await crypto.createSymKeyGenerator('HMAC').convertKey({ data: key })
  const mac = crypto.createMac('SHA256')
  await mac.init(sym)
  await mac.update({ data: message })
  return (await mac.doFinal()).data
}

// A new device-session key is generated locally and discarded immediately.
// Only the random installation ID is persisted, separately from user backups.
export async function signDevice(device: string, user: string): Promise<DeviceProof> {
  const value = '5dde4e1bdf9e4966b387ba58f4b3fdc3:' + device + ':' + user + ':0'
  const md = crypto.createMd('SHA256')
  await md.update({ data: new util.TextEncoder().encodeInto(value) })
  const digest = (await md.digest()).data
  const random = crypto.createRandom()
  let key = random.generateRandomSync(32).data
  while (!utils.isValidSecretKey(key)) key = random.generateRandomSync(32).data
  try {
    hashes.hmacSha256Async = hmac
    const publicKey = hex(getPublicKey(key, false))
    const signed = await signAsync(digest, key, { prehash: false, format: 'recovered' })
    if (signed.length !== 65) throw new Error('阿里云盘设备会话不可用')
    return { publicKey, signature: hex(signed.slice(1)) + hex(signed.slice(0, 1)) }
  } finally {
    key.fill(0)
  }
}
