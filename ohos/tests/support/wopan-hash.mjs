// Only the Wopan fixtures need CoreFileKit's synchronous hash stream.
import { createHash } from 'node:crypto'
export const woHash={
  createHash(algorithm){
    const hash=createHash(algorithm)
    return {update:bytes=>hash.update(Buffer.from(bytes)),digest:()=>hash.digest('hex')}
  }
}
