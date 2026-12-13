(() => {
  "use strict";
  if (typeof module !== "undefined" && module.exports) {
    module.exports = {roomCode, validate};
    return;
  }
  const $=id=>document.getElementById(id);
  const all=selector=>[...document.querySelectorAll(selector)];
  const make=(tag, text)=>{const x=document.createElement(tag);x.textContent=text;return x;};
  const toast=$("toast");
  let timer;
  function notify(text) {
    clearTimeout(timer);
    toast.textContent=text;
    timer=setTimeout(()=>{toast.textContent="";},2400);
  }
  const header=$("top"), menu=document.querySelector(".mobile-toggle");
  function expand(on) {
    header.classList.toggle("open",on);
    menu.setAttribute("aria-expanded",String(on));
    menu.setAttribute("aria-label",on?"关闭导航":"打开导航");
    menu.querySelector("use").setAttribute("href",on?"#close":"#menu");
  }
  menu.onclick=()=>expand(!header.classList.contains("open"));
  const nav=all("nav a"), sections=nav.map(a=>document.querySelector(a.hash));
  function scrollState() {
    header.classList.toggle("solid",scrollY>32);
    const top=header.offsetHeight+40;
    let current=-1;
    sections.forEach((s,i)=>{if(s.getBoundingClientRect().top<=top)current=i;});
    if($("download").getBoundingClientRect().top<=top) current=-1;
    nav.forEach((a,i)=>i===current?a.setAttribute("aria-current","location"):a.removeAttribute("aria-current"));
  }
  document.addEventListener("scroll",scrollState,{passive:true});
  window.addEventListener("resize",()=>{if(innerWidth>760)expand(false);scrollState();});
  scrollState();
  function pin(button,open) {
    button.setAttribute("aria-expanded",String(open));
    $(button.getAttribute("aria-controls")).hidden=!open;
  }
  const pins=all(".target");
  document.addEventListener("click",e=>{
    if(!menu.contains(e.target)) expand(false);
    pins.forEach(b=>{
      if(b.contains(e.target)) pin(b,b.getAttribute("aria-expanded")!=="true");
      else pin(b,false);
    });
    e.target.closest("[data-close]")?.closest("dialog").close();
  });
  document.addEventListener("keydown",e=>{
    if(e.key!=="Escape")return;
    if(header.classList.contains("open")){expand(false);menu.focus();}
    pins.forEach(b=>{if(b.getAttribute("aria-expanded")==="true"){pin(b,false);b.focus();}});
  });
  all("dialog").forEach(d=>d.addEventListener("click",event=>{
    if(event.target!==d) return;
    const r=d.getBoundingClientRect();
    if(event.clientX<r.left||event.clientX>r.right||event.clientY<r.top||event.clientY>r.bottom)d.close();
  }));
  const wind=document.querySelector(".wind");
  if(!matchMedia("(prefers-reduced-motion: reduce)").matches) {
    for(let i=0;i<28;i++){
      const f=document.createElement("i");
      f.style.cssText="left:"+(42+Math.random()*58)+"%;top:"+(25+Math.random()*67)+"%;--size:"+(3+Math.random()*9)+"px;--time:"+(1+Math.random()*1.6)+"s;--delay:"+Math.random()*2+"s";
      wind.append(f);
    }
  }
  let audio;
  const sound=$("sound");
  function tone(frequency,delay=0) {
    if(!audio||sound.getAttribute("aria-pressed")!=="true")return;
    const osc=audio.createOscillator(), gain=audio.createGain(), t=audio.currentTime+delay;
    osc.type="sine";osc.frequency.value=frequency;
    gain.gain.setValueAtTime(0,t);gain.gain.linearRampToValueAtTime(.065,t+.012);
    gain.gain.exponentialRampToValueAtTime(.0001,t+.31);
    osc.connect(gain);gain.connect(audio.destination);osc.start(t);osc.stop(t+.34);
  }
  sound.onclick=async()=>{
    const on=sound.getAttribute("aria-pressed")!=="true";
    try{
      if(on){audio??=new (window.AudioContext||window.webkitAudioContext)();await audio.resume();}
      sound.setAttribute("aria-pressed",String(on));
      sound.title=on?"关闭音效":"开启音效";
      sound.setAttribute("aria-label",sound.title);
      if(on){tone(330);tone(494,.075);tone(659,.16);}else await audio.suspend();
      notify(on?"音效已开启":"音效已关闭");
    }catch{notify("浏览器暂时无法播放音效");}
  };
  document.addEventListener("click",e=>{if(e.target.closest("button:not(#sound),summary"))tone(494);},true);
  const person=$("role-title").textContent, intro=$("role-detail").textContent;
  const roleButtons=all("[data-role]");
  roleButtons.forEach(b=>b.onclick=()=>{
    const side=b.dataset.role,isGhost=side==="ghost";
    roleButtons.forEach(x=>x.setAttribute("aria-pressed",String(x===b)));
    $("role-title").textContent=isGhost?"抓到一人，整局就赢。":person;
    $("role-detail").textContent=isGhost?"选中被抓到的人类，附上照片报告抓捕。主持人确认后立即获胜，哪怕比分落后。鬼队也可以做任务，争取在无人被抓时靠积分赢下比赛。":intro;
    document.querySelector(".role-play span").textContent=isGhost?"以鬼队试玩":"以人类试玩";
    document.querySelector(".role-play").dataset.play=side;
    $("map-play").dataset.play=side;
    document.querySelector(".map-poster").dataset.side=side;
  });
  function roomCode(raw){
    let value=raw.trim();
    if(value.includes("://")){
      let url;
      try{url=new URL(value);}catch{return "";}
      const app=url.protocol==="ghosttag:"&&url.host==="join"&&["","/"].includes(url.pathname);
      const web=url.origin==="https://ghost.insetext.com"&&url.pathname==="/join";
      const portal=url.origin==="https://insetext.com"&&["/ghost","/ghost/"].includes(url.pathname);
      if(!(app||web||portal)||url.username||url.password)return "";
      if(portal&&!url.search&&/^#join=[a-z0-9]{6}$/i.test(url.hash))value=url.hash.slice(6);
      else {
        if(url.hash||[...url.searchParams].length!==1)return "";
        value=url.searchParams.get("room")||"";
      }
    }
    return /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$/i.test(value)?value.toUpperCase():"";
  }
  const input=$("room-code"), hint=$("join-hint"), defaultHint=hint.textContent;
  function showJoin(){
    hint.textContent=defaultHint;hint.classList.remove("error");
    $("join-dialog").showModal();
  }
  $("join").onclick=showJoin;
  $("invite").onsubmit=e=>{
    e.preventDefault();
    const code=roomCode(input.value);
    hint.classList.toggle("error",!code);
    if(!code){hint.textContent="请输入 6 位房间码，不含 I、O、0、1，或粘贴有效邀请链接。";input.focus();return;}
    input.value=code;hint.textContent="若没有打开，请安装玩家端后手动输入 "+code+"。";
    location.href="ghosttag://join?room="+code;
  };
  function handleInvitation(){
    const query=new URLSearchParams(location.search);
    if(!query.has("room")&&!location.hash.startsWith("#join="))return;
    input.value=roomCode(query.get("room")||location.hash.slice(6));
    if(!$("join-dialog").open)showJoin();
    if(input.value)history.replaceState(null,"",location.pathname+"#join="+input.value);
  }
  handleInvitation();
  window.addEventListener("hashchange",handleInvitation);
  const catalog=window.GhostTagTasks;
  const db=new Map(catalog.map(t=>[t.id,t]));
  const recipes=window.GhostTagPresets;
  const storageKey="ghosttag:plan:1";
  function validate(p,cards=db){
    if(!p||p.version!==1||Object.keys(p).sort().join(",")!=="durationMinutes,ghostCount,locationMode,name,taskIds,version")
      throw Error("预设版本或字段不正确，请使用鬼抓人导出的 JSON。");
    if(typeof p.name!=="string"||!p.name.trim()||[...p.name].length>60||/[\u0000-\u001f\u007f]/.test(p.name)) throw Error("预设名称需为 1 至 60 个字。");
    if(!Number.isInteger(p.durationMinutes)||p.durationMinutes<1||p.durationMinutes>720)throw Error("时长需为 1 至 720 分钟。");
    if(!Number.isInteger(p.ghostCount)||p.ghostCount<1||p.ghostCount>49)throw Error("鬼队人数需为 1 至 49 人。");
    if(!["off","automatic","manual"].includes(p.locationMode))throw Error("请选择位置共享方式。");
    if(!Array.isArray(p.taskIds)||p.taskIds.length>52)throw Error("预设最多包含 52 张任务卡。");
    p.taskIds.forEach((id,i)=>{
      if(!cards.has(id)||p.taskIds.indexOf(id)!==i)throw Error("第 "+(i+1)+" 张任务卡不存在或重复。");
    });
    return p;
  }
  let picked=new Set(),current,filtered=[];
  const list=$("task-list"),category=$("category"),search=$("search-field"),taskAction=$("select-task");
  const form=$("plan"),fields=[$("plan-name"),$("duration"),$("ghosts"),$("sharing")];
  const read=()=>({version:1,name:fields[0].value.trim(),durationMinutes:fields[1].valueAsNumber,ghostCount:fields[2].valueAsNumber,locationMode:fields[3].value,taskIds:[...picked]});
  function note(msg,error=false){
    $("plan-state").textContent=msg;
    $("plan-state").classList.toggle("error",error);
  }
  function syncChoice(){
    const included=picked.has(current?.id);
    taskAction.querySelector("use").setAttribute("href",included?"#check":"#plus");
    taskAction.querySelector("span").textContent=included?"移出预设":"加入预设";
    taskAction.setAttribute("aria-pressed",String(included));
  }
  function preview(t,scroll=false){
    current=t;
    $("ticket-card").hidden=!t;
    $("no-match").hidden=!!t;
    $("shuffle").disabled=filtered.length<2;
    if(!t)return;
    for(const item of list.children){
      item.setAttribute("aria-pressed",String(item.dataset.id===t.id));
      if(scroll&&item.dataset.id===t.id)list.scrollTop=item.offsetTop-list.firstElementChild.offsetTop;
    }
    $("task-category").textContent=t.category;
    $("task-number").textContent="NO. "+t.id.slice(1);
    $("task-title").textContent=t.title;
    $("task-prompt").textContent=t.prompt;
    $("task-points").textContent="+"+t.points+" 分";
    syncChoice();
  }
  function filter(){
    const word=search.value.trim().toLowerCase();
    filtered=catalog.filter(t=>(!category.value||category.value===t.category)&&[t.id,t.title,t.category,t.prompt].join(" ").toLowerCase().includes(word));
    list.replaceChildren();
    filtered.forEach(t=>{
      const b=make("button","");b.dataset.id=t.id;
      b.append(make("span",t.id.slice(1)),make("b",t.title),make("small",t.category));
      b.onclick=()=>preview(t);list.append(b);
    });
    list.scrollTop=0;preview(filtered[0]);
  }
  for(const c of new Set(catalog.map(t=>t.category)))category.add(new Option(c,c));
  category.onchange=search.oninput=filter;
  $("reset-search").onclick=()=>{category.value=search.value="";filter();search.focus();};
  $("shuffle").onclick=()=>{const items=filtered.filter(t=>t!==current);if(items.length)preview(items[Math.floor(Math.random()*items.length)],true);};
  function save(){
    const p=read();
    $("plan-hint").textContent=(p.ghostCount>0&&p.ghostCount<=49?"至少需 "+(p.ghostCount+1)+" 名玩家。":"")+(p.locationMode==="off"?"本局不启用位置共享。":"玩家自行授权后才共享。");
    all(".kits button").forEach((b,i)=>b.setAttribute("aria-pressed",String(JSON.stringify(p)===JSON.stringify(recipes[i]))));
    try{validate(p);}catch(err){note(err.message,true);return;}
    try{localStorage.setItem(storageKey,JSON.stringify(p));note("已保存在此浏览器。");}catch{note("浏览器无法保存，请导出预设。");}
  }
  function updateSelection(){
    $("selected-count").textContent="已选 "+picked.size+" 张";
    $("plan-total").textContent="· "+picked.size;
    $("picked").replaceChildren();
    if(!picked.size)$("picked").append(make("li","暂不发布任务，也可以开赛后再选。"));
    for(const id of picked){
      const t=db.get(id),li=make("li",""),remove=make("button","");
      remove.type="button";remove.className="icon-button";
      remove.setAttribute("aria-label","移除"+t.title);
      remove.innerHTML='<svg aria-hidden="true"><use href="#close"/></svg>';
      remove.onclick=()=>{const next=li.nextElementSibling||li.previousElementSibling;picked.delete(id);updateSelection();$("picked").children[Math.max(0,[...picked].indexOf(next?.dataset.id))]?.querySelector("button")?.focus({preventScroll:true});};
      li.dataset.id=id;li.append(make("span",t.title),make("small",t.points+" 分"),remove);
      $("picked").append(li);
    }
    syncChoice();save();
  }
  function load(p){
    fields[0].value=p.name;fields[1].value=p.durationMinutes;fields[2].value=p.ghostCount;fields[3].value=p.locationMode;
    picked=new Set(p.taskIds);updateSelection();
  }
  taskAction.onclick=()=>{
    if(!current)return;
    const add=!picked.has(current.id);
    if(add)picked.add(current.id);else picked.delete(current.id);
    updateSelection();notify((add?"已加入预设":"已移出预设")+" · 共 "+picked.size+" 张");
  };
  let previous;
  const restore=$("restore-plan");
  function replacePlan(p) {
    try {
      const current=validate(read());
      if(JSON.stringify(current)===JSON.stringify(p))return;
      previous=current;
      restore.hidden=false;
      try{localStorage.setItem(storageKey+":previous",JSON.stringify(previous));}catch{}
    }catch{}
    load(p);
  }
  restore.onclick=()=>{if(previous)replacePlan(previous);};
  for(const r of recipes){
    const b=make("button",r.name);b.onclick=()=>replacePlan(r);document.querySelector(".kits").append(b);
  }
  form.oninput=save;
  form.onsubmit=e=>{
    e.preventDefault();
    try{
      const p=validate(read()),blob=new Blob([JSON.stringify(p,null,2)+"\n"],{type:"application/json"});
      const a=document.createElement("a");
      a.href=URL.createObjectURL(blob);a.download="GhostTag-"+p.name.replace(/[^\p{L}\p{N}_-]/gu,"_")+".json";
      document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(a.href),30000);
      note("预设已生成，可在新版 Mac 主持台建房时导入。");
    }catch(err){note(err.message,true);}
  };
  $("import-plan").onclick=()=>$("file").click();
  $("file").onchange=async e=>{
    const file=e.target.files[0];if(!file)return;
    try{
      if(file.size>16384)throw Error("预设过大，请选择不超过 16 KB 的 JSON 文件。");
      replacePlan(validate(JSON.parse(await file.text())));note("已导入 "+picked.size+" 张开场任务。");
    }catch(err){note(err instanceof SyntaxError?"不是有效的 JSON 文件。":err.message,true);}
    finally{e.target.value="";}
  };
  filter();
  let initial=recipes[0];
  try {
    const old=localStorage.getItem(storageKey+":previous");
    if(old){previous=validate(JSON.parse(old));restore.hidden=false;}
  }catch{}
  try{const saved=localStorage.getItem(storageKey);if(saved)initial=validate(JSON.parse(saved));}catch{}
  load(initial);
})();
