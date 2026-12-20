"""The phone page (tailnet only): memory, Gemini import, lecture uploads, spending."""

PAGE = r"""<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>ChatGPT · Kobo</title>
<style>
:root{--fg:#0d0d0d;--mut:#5d5d5d;--line:#e5e5e5;--bg:#fff;--soft:#f4f4f4;--acc:#0d0d0d}
*{box-sizing:border-box}body{margin:0;font:16px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI","Noto Sans TC",sans-serif;color:var(--fg);background:var(--bg)}
header{position:sticky;top:0;background:rgba(255,255,255,.92);backdrop-filter:blur(8px);border-bottom:1px solid var(--line);padding:14px 18px;display:flex;align-items:center;gap:10px;z-index:2}
header b{font-size:18px}header span{color:var(--mut);font-size:13px}
nav{display:flex;gap:6px;padding:10px 14px;overflow-x:auto;border-bottom:1px solid var(--line)}
nav button{border:1px solid var(--line);background:#fff;border-radius:999px;padding:7px 14px;font-size:14px;white-space:nowrap}
nav button.on{background:var(--acc);color:#fff;border-color:var(--acc)}
main{max-width:720px;margin:0 auto;padding:16px 16px 80px}
section{display:none}section.on{display:block}
h2{font-size:20px;margin:6px 0 12px}p.mut,.mut{color:var(--mut);font-size:14px}
.card{border:1px solid var(--line);border-radius:16px;padding:14px;margin:12px 0;background:#fff}
.row{display:flex;gap:10px;align-items:flex-start}
.mem{display:flex;gap:10px;align-items:flex-start;padding:10px 0;border-bottom:1px solid var(--line)}
.mem:last-child{border-bottom:0}.mem div{flex:1}.mem small{color:var(--mut)}
button.btn{border:0;background:var(--acc);color:#fff;border-radius:999px;padding:10px 18px;font-size:15px}
button.ghost{border:1px solid var(--line);background:#fff;color:var(--fg);border-radius:999px;padding:7px 12px;font-size:14px}
button:disabled{opacity:.4}
textarea,input[type=text]{width:100%;border:1px solid var(--line);border-radius:12px;padding:12px;font:inherit;background:var(--soft)}
textarea{min-height:180px}
.prompt{background:var(--soft);border-radius:12px;padding:12px;font-size:14px;white-space:pre-wrap}
.bar{height:8px;background:var(--soft);border-radius:4px;overflow:hidden}.bar i{display:block;height:100%;background:var(--acc);width:0}
.switch{display:flex;justify-content:space-between;align-items:center;padding:6px 0}
.days{display:flex;align-items:flex-end;gap:4px;height:120px;margin-top:10px}.days div{flex:1;background:var(--fg);border-radius:3px 3px 0 0;min-height:2px}
.chk{display:flex;gap:10px;padding:8px 0;border-bottom:1px solid var(--line)}.chk input{margin-top:5px}
.toast{position:fixed;left:50%;bottom:24px;transform:translateX(-50%);background:#0d0d0d;color:#fff;padding:10px 16px;border-radius:999px;font-size:14px;opacity:0;transition:.2s;pointer-events:none}
.toast.on{opacity:1}
</style></head><body>
<header><b>ChatGPT</b><span>Kobo Sage 版 · 管理</span></header>
<nav><button data-s="mem" class="on">記憶</button><button data-s="gem">從 Gemini 匯入</button><button data-s="rec">課堂錄音</button><button data-s="use">用量</button></nav>
<main>
<section id="mem" class="on">
 <h2>記憶</h2>
 <div class="card switch"><div><b>參考已儲存的記憶</b><div class="mut">ChatGPT 會在回答時用到這些記憶，並在聊天中自動新增。</div></div><input type="checkbox" id="memon"></div>
 <div class="card"><div class="row"><input type="text" id="memadd" placeholder="新增一則記憶，例如：我是國三學生"><button class="btn" id="memaddb">新增</button></div></div>
 <div class="card" id="memlist"></div>
 <p><button class="ghost" id="memclear">全部清除</button></p>
</section>
<section id="gem">
 <h2>從 Gemini 匯入記憶</h2>
 <div class="card"><b>1. 在 Gemini 問這句</b>（手機 App 或 gemini.google.com 都可以），把它的回答整段複製：
 <div class="prompt" id="gprompt">請完整列出你目前記得關於我的所有資訊，包括「已儲存的資訊」（Saved info）裡的每一則，以及你從我們過去對話中知道的我的偏好、身分、興趣、正在進行的事。每行一則，不要省略、不要摘要，也不要加入你不確定的內容。</div>
 <p><button class="ghost" id="gcopy">複製這句</button> <a class="mut" href="https://gemini.google.com/saved-info" target="_blank">也可以打開 Gemini 已儲存的資訊頁面 ›</a></p></div>
 <div class="card"><b>2. 貼上 Gemini 的回答</b><textarea id="gtext" placeholder="貼在這裡…"></textarea>
 <p><button class="btn" id="gprev">整理成 ChatGPT 記憶</button></p></div>
 <div class="card" id="gres" style="display:none"><b>3. 勾選要匯入的記憶</b><div id="glist"></div><p><button class="btn" id="gdo">匯入</button></p></div>
</section>
<section id="rec">
 <h2>課堂錄音 → 重點筆記</h2>
 <p class="mut">把 DJI Mic 3 的錄音（WAV、MP3、M4A 都可以）傳上來，Pi 會轉成逐字稿並整理重點，完成後出現在 Kobo 上 ChatGPT 的對話列表，可以接著追問。也可以在 Kobo 上用藍牙麥克風直接錄。</p>
 <div class="card"><input type="file" id="file" accept="audio/*,video/*,.wav,.mp3,.m4a,.aac,.flac,.ogg,.opus"><p><button class="btn" id="up">上傳並整理</button></p>
 <div class="bar"><i id="upbar"></i></div><p class="mut" id="upmsg"></p></div>
 <div class="card" id="classlist"></div>
</section>
<section id="use">
 <h2>用量</h2>
 <div class="card"><div class="switch"><div><b>今天</b></div><div id="utoday"></div></div><div class="switch"><div><b>這個月</b></div><div id="umonth"></div></div>
 <div class="switch"><div><b>每日上限（美元）</b><div class="mut">超過後今天就不再回答</div></div><input type="text" id="ubudget" style="width:90px"></div>
 <div class="days" id="udays"></div></div>
</section>
</main>
<div class="toast" id="toast"></div>
<script>
const $=s=>document.querySelector(s);
function toast(t){const e=$('#toast');e.textContent=t;e.classList.add('on');setTimeout(()=>e.classList.remove('on'),2200)}
async function api(p,b){const r=await fetch(p,b===undefined?{}:{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)});
 const j=await r.json().catch(()=>({error:'HTTP '+r.status}));if(!r.ok||j.error){toast(j.error||('錯誤 '+r.status));throw j}return j}
document.querySelectorAll('nav button').forEach(b=>b.onclick=()=>{document.querySelectorAll('nav button,section').forEach(x=>x.classList.remove('on'));b.classList.add('on');$('#'+b.dataset.s).classList.add('on');load(b.dataset.s)});
{const h=(location.hash||'').slice(1);const b=h&&document.querySelector('nav button[data-s="'+h+'"]');if(b)setTimeout(()=>b.click(),0)}
function esc(s){return String(s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}
async function loadMem(){const j=await api('/api/memory');$('#memon').checked=j.enabled;
 $('#memlist').innerHTML=j.items.length?j.items.map(m=>`<div class="mem"><div>${esc(m.text)}<br><small>${new Date(m.ts*1000).toLocaleDateString()} · ${esc(m.source||'')}</small></div><button class="ghost" data-id="${m.id}">刪除</button></div>`).join(''):'<p class="mut">還沒有記憶。</p>';
 $('#memlist').querySelectorAll('button').forEach(b=>b.onclick=async()=>{await api('/api/memory/delete',{id:b.dataset.id});loadMem()})}
$('#memon').onchange=async e=>{await api('/api/settings',{memory_enabled:e.target.checked});toast(e.target.checked?'記憶已開啟':'記憶已關閉')};
$('#memaddb').onclick=async()=>{const t=$('#memadd').value.trim();if(!t)return;await api('/api/memory/add',{text:t,source:'manual'});$('#memadd').value='';loadMem()};
$('#memclear').onclick=async()=>{if(confirm('確定清除全部記憶？')){await api('/api/memory/clear',{});loadMem()}};
$('#gcopy').onclick=()=>{navigator.clipboard.writeText($('#gprompt').textContent).then(()=>toast('已複製'))};
$('#gprev').onclick=async()=>{const t=$('#gtext').value.trim();if(!t)return toast('先貼上 Gemini 的回答');$('#gprev').disabled=true;$('#gprev').textContent='整理中…';
 try{const j=await api('/api/memory/import/preview',{text:t,source:'Gemini'});$('#gres').style.display='block';
 $('#glist').innerHTML=j.items.length?j.items.map((m,i)=>`<label class="chk"><input type="checkbox" checked data-i="${i}"><span>${esc(m)}</span></label>`).join(''):'<p class="mut">沒有找到新的記憶（可能都已經存在）。</p>';window._gi=j.items}
 finally{$('#gprev').disabled=false;$('#gprev').textContent='整理成 ChatGPT 記憶'}};
$('#gdo').onclick=async()=>{const items=[...document.querySelectorAll('#glist input:checked')].map(x=>window._gi[+x.dataset.i]);if(!items.length)return;
 const j=await api('/api/memory/import/commit',{items,source:'Gemini'});toast('已匯入 '+j.added+' 則');$('#gres').style.display='none';$('#gtext').value=''};
async function loadClass(){const j=await api('/api/convs');const c=j.convs.filter(x=>x.kind==='class');
 $('#classlist').innerHTML=c.length?c.map(x=>`<div class="mem"><div><b>${esc(x.title)}</b><br><small>${x.status==='processing'?esc(x.progress||'處理中'):x.status==='error'?esc(x.progress||'失敗'):'完成 · '+new Date(x.updated*1000).toLocaleString()}</small></div></div>`).join(''):'<p class="mut">還沒有課堂筆記。</p>';
 if(c.some(x=>x.status==='processing'))setTimeout(loadClass,4000)}
$('#up').onclick=()=>{const f=$('#file').files[0];if(!f)return toast('先選一個錄音檔');const x=new XMLHttpRequest();
 x.open('PUT','/api/class/upload?name='+encodeURIComponent(f.name));x.upload.onprogress=e=>{if(e.lengthComputable){$('#upbar').style.width=(e.loaded/e.total*100)+'%';$('#upmsg').textContent='上傳 '+Math.round(e.loaded/1048576)+' / '+Math.round(e.total/1048576)+' MB'}};
 x.onload=()=>{$('#up').disabled=false;if(x.status==200){$('#upmsg').textContent='上傳完成，Pi 正在整理，完成後會出現在 Kobo 上。';loadClass()}else{$('#upmsg').textContent='失敗：'+x.responseText.slice(0,200)}};
 x.onerror=()=>{$('#up').disabled=false;$('#upmsg').textContent='上傳失敗（網路中斷）'};$('#up').disabled=true;x.send(f)};
async function loadUse(){const j=await api('/api/usage');$('#utoday').textContent='US$ '+j.today.toFixed(3);$('#umonth').textContent='US$ '+j.month.toFixed(2);$('#ubudget').value=j.budget;
 const mx=Math.max(0.01,...j.days.map(d=>d.total));$('#udays').innerHTML=j.days.map(d=>`<div title="${d.day} US$${d.total.toFixed(3)}" style="height:${d.total/mx*100}%"></div>`).join('')}
$('#ubudget').onchange=async e=>{await api('/api/settings',{daily_budget:parseFloat(e.target.value)||2});toast('已更新上限')};
function load(s){({mem:loadMem,rec:loadClass,use:loadUse})[s]?.()}
loadMem();
</script></body></html>"""
