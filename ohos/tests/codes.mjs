import assert from 'node:assert/strict'
import {test} from 'node:test'
import {grayFrame, cropCode} from '../entry/src/main/ets/cloud/CodePixels.ts'

test('NV21 input has neutral chroma and rejects invalid sizes', () => {
  const pixels = new Uint8Array([32,64,96,255, 96,64,32,255, 0,0,0,255, 255,255,255,255])
  assert.deepEqual([...new Uint8Array(grayFrame(pixels.buffer,2,2))],[64,64,0,255,128,128])
  assert.throws(() => grayFrame(pixels.buffer,1,4))
  assert.throws(() => grayFrame(pixels.buffer,4,4))
})

test('only the code area survives cropping, even at a viewport edge', () => {
  const gray = new Uint8Array(120*80).fill(111)
  for (let row=40; row<80; row++) gray.fill(0,120*row,120*row+40)
  const {side,rgba}=cropCode(gray.buffer,120,80,{left:0,top:40,right:40,bottom:80})
  assert.equal(side,56)
  const pixels=new Uint8Array(rgba)
  assert.equal(pixels.includes(111),false)
  for(let y=0;y<side;y++) for(let x=0;x<side;x++){
    const i=4*(y*side+x)
    assert.equal(pixels[i],x>=8 && x<48 && y>=8 && y<48 ? 0 : 255)
    assert.equal(pixels[i+3],255)
  }
  for(const right of [28,99,121,NaN]) {
    assert.equal(cropCode(gray.buffer,120,80,{left:0,top:40,right,bottom:80}),undefined)
  }
})
