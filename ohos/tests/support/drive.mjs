import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { createHash, randomUUID, randomBytes } from 'node:crypto'

const common = ['Files.ts', 'ContentLinks.ts', 'ShareCapabilities.ts', 'drives/Protocol.ts', 'drives/FamilySpaces.ts']

// Non-persistent upload fixtures have no reservations from a prior process.
export const emptyCopyRecovery = {async open() {
  return {rows: () => [], shows: () => true, busy: () => false, hasTarget: () => false,
    register() {}, pause() {}, forget() {}}
}}

export function loadDrive(files, names, env={}) {
  const listing = files.includes('drives/Pan123.ets') && !files.includes('Pan123Listing.ets') ? ['Pan123Listing.ets'] : []
  const parts = files.includes('uploads/UploadSession.ets') && !files.includes('uploads/UploadParts.ts') ? ['uploads/UploadParts.ts'] : []
  const source = [...common,...listing,...parts,...files].map(file =>
    readFileSync(new URL('../../entry/src/main/ets/cloud/' + file, import.meta.url), 'utf8')
      .replace(/^import .+$/gm, '').replace(/^export /gm, '')).join('\n')
  const context = {
    util: {
      generateRandomUUID:()=>randomUUID(), TextDecoder:{create:encoding=>({decodeToString:bytes=>new TextDecoder(encoding).decode(bytes)})},
      TextEncoder:class { encodeInto(text){return new TextEncoder().encode(text)} },
      Base64Helper:class {
        decodeSync(s){return Buffer.from(s,'base64')}
        encodeToStringSync(data){return Buffer.from(data).toString('base64')}
      }
    },
    cryptoFramework:{createRandom:()=>({generateRandomSync:n=>({data:randomBytes(n)})})},
    setTimeout:fn=>fn(), ...env
  }
  if (files.includes('drives/Pan123.ets')) {
    context.hash ??= {createHash(algorithm) {
      const digest = createHash(algorithm)
      return {update: data => digest.update(new Uint8Array(data)), digest: () => digest.digest('hex')}
    }}
  }
  if (files.includes('uploads/UploadQueue.ets') && !files.includes('uploads/CopyRecovery.ets')) {
    context.CopyRecovery ??= emptyCopyRecovery
  }
  const script=stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn {'+names.join(',')+'}'
  return new Function(...Object.keys(context),script)(...Object.values(context))
}

export function driveFixture(Type, platform, responses, details={}) {
  const calls=[]
  const login={platform,access:'sample',device:'device',subject:'person',client:'web',cookie:false,...details}
  const http={
    async send(req){
      const path=new URL(req.path,'https://example.test')
      calls.push({...req,url:path,params:path.searchParams,
        payload:req.body && req.body[0]==='{' ? JSON.parse(req.body) : new URLSearchParams(req.body)})
      const next=responses.shift()
      assert.ok(next,'unexpected request '+path.pathname)
      if (next instanceof Error) throw next
      if (typeof next==='function') return next(calls.at(-1))
      return next
    },
    close(){}
  }
  return {drive:new Type(login,http),calls,login}
}
