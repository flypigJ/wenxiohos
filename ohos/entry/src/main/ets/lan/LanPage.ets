// The secret stays in the URL fragment. The public page has no access to any file
// or text until the server receives a matching per-session token for a request.
export const LAN_HTML: string = `<!doctype html>
<html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>文析 · 局域网互传</title>
<style>
*{box-sizing:border-box}body{background:#f4f6fa;color:#18243d;font:16px/1.55 system-ui;margin:0}
main{max-width:780px;margin:36px auto;padding:0 18px}h1{font-size:26px}h2{font-size:18px;margin:0 0 14px}
section{border-radius:18px;padding:20px;margin-top:16px;background:white}button,label{background:#235edf;color:white;border:0;padding:11px 17px;font-size:15px;cursor:pointer;border-radius:22px;display:inline-block;margin:4px 0}
textarea{width:100%;border:1px solid #dce4f4;border-radius:10px;padding:12px;font:inherit}p{color:#596681}
#msg{white-space:pre-wrap;overflow-wrap:anywhere;user-select:all}#files button{display:block;width:100%;text-align:left;color:#235edf;background:#eff4ff;overflow-wrap:anywhere}
</style>
<main><h1>局域网互传</h1><p id="status">正在配对…</p>
<div id="ui" hidden><section><h2>发送到设备</h2><textarea id="text" rows="3" maxlength="4000" placeholder="输入文字或链接"></textarea>
<button id="send">发送文字</button> <label>发送文件<input type="file" multiple hidden id="pick"></label><p id="result"></p></section>
<section><h2>设备分享</h2><p id="msg"></p><div id="files"></div><button id="refresh">刷新</button></section></div></main>
<script>
const el=id=>document.getElementById(id), token=location.hash.slice(1);
history.replaceState(null,'',location.pathname);
async function send(path,body) {
  const response=await fetch(path,{method:body===undefined?'GET':'POST',headers:{'X-Wenxi':token},body,credentials:'omit',redirect:'error',cache:'no-store'});
  if(!response.ok)throw Error(await response.text()||'连接已关闭');
  return response;
}
async function refresh(){
  try {
    const data=await (await send('/state')).json();
    el('ui').hidden=false;el('status').textContent='已配对。只在可信局域网使用，关闭手机端服务后链接失效。';
    el('msg').textContent=data.text||'暂时没有分享文字';el('files').replaceChildren();
    data.files.forEach(file=>{
      const btn=document.createElement('button');
      btn.textContent='下载  '+file.name+'  ·  '+Math.ceil(file.size/1024)+' KB';
      btn.onclick=()=>{
        const form=document.createElement('form'),secret=document.createElement('input');
        form.action='/get/'+file.id; form.method='POST';secret.type='hidden';secret.name='key';
        secret.value=token;form.append(secret);document.body.append(form);form.submit();form.remove();
      };el('files').append(btn);
    });
  } catch(e) {el('status').textContent='连接失效，请重新扫描设备上的二维码。';el('ui').hidden=true}
}
el('refresh').onclick=refresh;
el('send').onclick=async()=>{
  if(!el('text').value.trim())return;
  try{await send('/text',el('text').value);el('text').value='';el('result').textContent='文字已发送'}
  catch(e){el('result').textContent=e.message}
};
el('pick').onchange=async()=>{
  const input=el('pick');input.disabled=true;
  try {
    for(const file of input.files){
      if(file.size>2147483648)throw Error('单个文件不能超过 2 GB');
      el('result').textContent='正在发送 '+file.name;
      await send('/put/'+encodeURIComponent(file.name),file);
    }
    el('result').textContent='文件已发送';
  } catch(e){el('result').textContent=e.message}
  finally{input.disabled=false;input.value=''}
};
refresh();
</script></html>`
