import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'

const source = ['Backdrop.ts','WallpaperFile.ets'].map(name =>
  readFileSync(new URL('../entry/src/main/ets/core/'+name,import.meta.url),'utf8')
    .replace(/^import .+$/gm,'').replace(/^export /gm,'')).join('\n')
const load = new Function('fs','fileUri','photoAccessHelper','deviceInfo','image','util',
  stripTypeScriptTypes(source,{mode:'transform'})+'\nreturn WallpaperFile')
const photo = 'file://media/Photo/101/IMG_sample/%E6%A0%B7%E4%BE%8B.jpg'
const ctx = {filesDir:'/sandbox/files'}
const dir = ctx.filesDir+'/wallpapers'
const id = '01234567-89AB-CDEF-0123-456789ABCDEF'
const prefix = dir+'/w-0123456789abcdef0123456789abcdef-'
const jpeg = Uint8Array.of(255,216,255,224,0,0,0,0,0,0,0,0,0,0,255,217)

// Only synthetic descriptors, metadata and pixels. No system picker or real files.
function fixture(options={}) {
  const c = {version:26,width:4096,height:3072,mime:'image/jpeg',size:1024,location:1,orientation:'Top-left',uris:[photo],...options}
  const state = {opened:[],removed:[],stats:[],transforms:[],live:new Set(),files:new Map(),folder:false}
  const maybe = stage => { if(c.fail===stage) throw new Error('private '+photo) }
  const add = key => {assert.ok(!state.live.has(key));state.live.add(key);return key}
  const drop = key => {assert.ok(state.live.delete(key))}
  const stat = path => {
    const input = path===photo
    if(!input && !(path===dir && state.folder) && !state.files.has(path)) throw new Error('missing')
    return {
      size:input?c.size:state.files.get(path)?.length, location:c.location,
      isFile:()=>path!==dir && !c.notFile,isDirectory:()=>path===dir,
      isSymbolicLink:()=>path===c.symlink
    }
  }
  const fs = {
    OpenMode:{READ_ONLY:0,WRITE_ONLY:1,CREATE:64,NOFOLLOW:128},
    async stat(path){state.stats.push(path);return stat(path)},
    statSync:stat,lstatSync:stat,
    listFileSync(path,options){
      assert.equal(path,dir)
      assert.equal(options.recursion,false)
      return [...state.files.keys()].map(p=>p.slice(dir.length+1)).slice(0,options.listNum)
    },
    accessSync:path=>path===dir?state.folder:state.files.has(path),
    mkdirSync(path){assert.equal(path,dir);state.folder=true},
    async open(path,mode) {
      state.opened.push(path)
      if(path===photo) assert.equal(mode,0)
      else {
        assert.equal(mode,193)
        assert.ok(path.startsWith(prefix))
        assert.ok(!state.files.has(path))
        state.files.set(path,new Uint8Array())
      }
      return {fd:add(path)}
    },
    openSync(path,mode){assert.equal(mode,128);assert.ok(state.files.has(path));return {fd:add(path)}},
    async close(file){drop(file.fd);if(file.fd!==photo) maybe('close')},
    closeSync(file){drop(file.fd)},
    async fsync(){maybe('fsync')},
    readSync(path,buf,{offset,length}){
      const data=state.files.get(path).slice(offset,offset+length)
      new Uint8Array(buf).set(data)
      return data.length
    },
    unlinkSync(path){assert.ok(path.startsWith(dir+'/w-'));state.removed.push(path);state.files.delete(path)}
  }
  const fileUri = {FileUri:class {isRemoteUri(){return !!c.remote}}, getUriFromPath:path=>'file://app'+path}
  const picker = {
    PhotoSelectOptions:class {}, PhotoViewMIMETypes:{IMAGE_TYPE:'image/*'},
    PhotoViewPicker:class {async select(options){state.picker=options;maybe('picker');return {photoUris:c.uris}}},
    PhotoKeys:{PHOTO_TYPE:'media_type',POSITION:'position'},PhotoType:{IMAGE:1},
    PositionType:{LOCAL:1,LOCAL_AND_CLOUD:3},
    OperationType:{BEGIN_WRAP:11,EQUAL_TO:1,AND:7,IN:9,END_WRAP:12}
  }
  const image = {
    PropertyKey:{ORIENTATION:'Orientation'},DecodingDynamicRange:{SDR:1},PackingDynamicRange:{SDR:1},
    PixelMapFormat:{RGBA_8888:3},
    createImageSource(fd){
      assert.equal(fd,photo)
      add('source')
      return {
        async getImageInfo(){maybe('info');return {mimeType:c.mime,size:{width:c.width,height:c.height}}},
        async getImageProperty(key){assert.equal(key,'Orientation');maybe('exif');return c.orientation},
        async createPixelMap(opts) {
          state.decode=opts
          maybe('decode')
          const size={...opts.desiredSize}
          if(c.fail==='oversize')size.width=4000
          add('pixels')
          return {
            async getImageInfo(){return {size}},
            async flip(x,y){state.transforms.push([x,y])},
            async rotate(deg){maybe('rotate');state.transforms.push(deg);if(deg!==180)[size.width,size.height]=[size.height,size.width]},
            async release(){drop('pixels')}
          }
        },
        async release(){drop('source')}
      }
    },
    createImagePacker() {
      maybe('packer')
      add('packer')
      return {
        async packToFile(map,fd,options) {
          assert.ok(map.getImageInfo && state.live.has('pixels'))
          state.pack=options
          state.files.set(fd,c.fail==='truncated'?jpeg.slice(0,-1):jpeg.slice())
          maybe('pack')
        },
        async release(){drop('packer');maybe('release')}
      }
    }
  }
  const service=load(fs,fileUri,picker,{sdkApiVersion:c.version},image,{generateRandomUUID:()=>id})
  return {s:state,c,choose:()=>service.choose(ctx),uri:a=>service.uri(ctx,a),remove:a=>service.remove(ctx,a),
    restore:raw=>service.restore(ctx,raw)}
}

test('one chosen local photo becomes one downsampled, orientation-corrected, metadata-free private JPEG',async()=>{
  for(const [orientation,steps] of [
    ['Top-left',[]],['Top-right',[[true,false]]],['3',[180]],['Bottom-left',[[false,true]]],
    ['Left-top',[[true,false],270]],['Right-top',[90]],['7',[[true,false],90]],['Left-bottom',[270]]
  ]){
    const {s,choose,uri,remove}=fixture({orientation,location:3})
    const asset=await choose()
    const swapped=steps.includes(90)||steps.includes(270)
    assert.deepEqual([asset.width,asset.height],swapped?[1920,2560]:[2560,1920])
    assert.deepEqual(s.transforms,steps)
    assert.equal(s.picker.MIMEType,'image/*')
    assert.equal(s.picker.maxSelectNumber,1)
    assert.deepEqual(s.picker.assetFilter.find(row=>row.field==='position').value,[1,3])
    assert.deepEqual(s.decode.desiredSize,{width:2560,height:1920})
    assert.equal(s.decode.desiredDynamicRange,1)
    assert.equal(s.pack.format,'image/jpeg')
    assert.equal(s.pack.needsPackProperties,false)
    assert.equal(uri(asset),'file://app'+prefix+asset.width+'x'+asset.height+'.jpg')
    assert.ok(!JSON.stringify(asset).includes('IMG_sample'))
    remove(asset);remove(asset)
    assert.equal(uri(asset),'')
    assert.equal(s.removed.length,1)
    assert.equal(s.files.size,0)
    assert.equal(s.live.size,0)
  }
})

test('API 18 checks the descriptor, never enlarges a small image and tolerates missing EXIF',async()=>{
  const {s,choose}=fixture({version:18,width:120,height:10,mime:'image/png',fail:'exif'})
  const asset=await choose()
  assert.equal(s.picker.assetFilter,undefined)
  assert.deepEqual(s.stats,[photo])
  assert.deepEqual([asset.width,asset.height],[120,10])
  assert.deepEqual(s.transforms,[])
  assert.equal(s.live.size,0)
})

test('cancel, duplicate picker, remote URI and nonlocal files do not create a wallpaper',async()=>{
  const empty=fixture({uris:[]})
  const choice=empty.choose()
  await assert.rejects(empty.choose(),/正在选择/)
  assert.equal(await choice,undefined)
  assert.equal(empty.s.opened.length,0)
  for(const options of [{uris:[photo,photo]},{remote:true},{location:2},{location:0},{version:18,location:2},
    ...['file://docs/a','https://outside.test/a','file://media/Photo/12/%2e%2e/x','file://media/Photo/12/p%2Fq',
      photo+'?networkid=x'].map(uri=>({uris:[uri]}))]) {
    const {s,choose}=fixture(options)
    await assert.rejects(choose(),/本机|只选择/)
    assert.equal(s.opened.length,options.version===18?1:0)
    assert.equal(s.live.size,0)
    assert.equal(s.files.size,0)
  }
})

test('unsupported, extreme or oversized sources are rejected before pixel allocation',async()=>{
  for(const options of [{notFile:true},{size:0},{size:33554433},{mime:'image/svg+xml'},{mime:'video/mp4'},
    {width:0},{width:1.5},{width:8193,height:6144},{width:6000,height:5000,mime:'image/png'},
    {width:121,height:10},{width:10,height:121}]) {
    const {s,choose}=fixture(options)
    await assert.rejects(choose(),(options.width===121||options.height===121)?/裁剪/:/图片/)
    assert.equal(s.decode,undefined)
    assert.equal(s.live.size,0)
    assert.equal(s.files.size,0)
  }
})

test('failures release descriptors and image objects and remove only an incomplete new file',async()=>{
  for(const fail of ['picker','info','decode','oversize','rotate','packer','pack','release','fsync','close','truncated']){
    const {s,choose}=fixture({fail,orientation:'6'})
    await assert.rejects(choose(),error=>!error.message.includes(photo))
    assert.equal(s.live.size,0,fail)
    assert.equal(s.files.size,0,fail)
    assert.ok(s.removed.every(path=>path===prefix+'1920x2560.jpg'))
  }
})

test('a metadata mismatch, collision, symlink or malformed file cannot expose or erase another file',async()=>{
  const {s,c,choose,uri,remove}=fixture()
  const asset=await choose()
  const path=dir+'/'+asset.name
  await assert.rejects(choose(),/保存/)
  for(const invalid of [{...asset,name:'../'+asset.name},{...asset,width:2},{...asset,name:'unrelated.jpg'},undefined]){
    assert.equal(uri(invalid),'')
    remove(invalid)
  }
  for(const link of [dir,path]){
    c.symlink=link
    assert.equal(uri(asset),'')
    remove(asset)
  }
  assert.equal(s.removed.length,0)
  c.symlink=undefined
  assert.ok(uri(asset))
  s.files.set(path,new Uint8Array(64))
  assert.equal(uri(asset),'')
  remove(asset)
  assert.equal(s.live.size,0)
})

test('only cold restore of a valid configuration reclaims orphaned private drafts',async()=>{
  for (const invalid of [false,true]) {
    const {s,c,choose,restore}=fixture()
    const day=await choose()
    const night={...day,name:day.name.replace('w-01','w-ba')}
    const stale=day.name.replace('w-01','w-ca')
    const alias=day.name.replace('w-01','w-da')
    const extra=[night.name,stale,alias,'album.jpg','../'+stale,'w-unknown.jpg']
    for (const name of extra) s.files.set(dir+'/'+name,jpeg.slice())
    c.symlink=dir+'/'+alias
    const crop={zoom:1,x:0.5,y:0.5}
    const scene=image=>({image,phone:crop,wide:crop,brightness:100,blur:0})
    const config={day:scene(day),night:scene(night),material:0,opacity:86}
    restore(invalid?'{"day":':JSON.stringify(config))
    assert.deepEqual(s.removed,invalid?[]:[dir+'/'+stale])
    restore('')
    assert.deepEqual(s.removed,invalid?[]:[dir+'/'+stale])
    for (const name of [day.name,...extra.filter(name=>name!==stale)]) {
      assert.ok(s.files.has(dir+'/'+name))
    }
  }
})
