// Minimal declarations for the unmodified @noble/secp256k1 3.3.0 JS module.
// The distribution and MIT license are described in ohos/docs/third-party.md.
export interface SecretValidation {
  isValidSecretKey(key: Uint8Array): boolean
}
export interface AsyncHashes {
  hmacSha256Async: (key: Uint8Array, message: Uint8Array) => Promise<Uint8Array>
}
export interface SignatureOptions {
  prehash: boolean
  format: string
}
export declare const utils: SecretValidation
export declare const hashes: AsyncHashes
export declare function getPublicKey(secret: Uint8Array, compressed: boolean): Uint8Array
export declare function signAsync(message: Uint8Array, secret: Uint8Array, options: SignatureOptions): Promise<Uint8Array>
