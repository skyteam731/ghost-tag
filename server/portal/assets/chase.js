// The demo has its own board and simulated clock. It never joins a room.
(() => {
  "use strict";
  const sites = [
    ["钟楼", 2, "钟声每隔 3 秒响一次。从第一声到第五声用了多久？", "12 秒", "15 秒"],
    ["花铺", 1, "招牌依次亮起红、黄、绿三色。第八次是什么颜色？", "黄色", "绿色"],
    ["天台", 2, "面对北方，先右转再转身，最后朝哪边？", "西边", "东边"],
    ["拱桥", 1, "桥栏依次是圆、方、圆、方。下一块是什么？", "圆形", "方形"],
    ["十字街", 3, "橱窗密码是 2、5、11、23。按同一规律，下一项是？", "47", "46"],
    ["书店", 1, "书架从左数第五本，也是从右数第四本。一共有几本书？", "8 本", "9 本"],
    ["车站", 2, "末班车 21:05 到站，提前 12 分钟到站台。几点到？", "20:53", "20:57"],
    ["茶馆", 1, "牌匾从左到右写着「春风茶馆」。倒数第二个字是？", "茶", "风"],
    ["小公园", 2, "四盏路灯排成一行，间隔 6 米。首尾相距多少米？", "18 米", "24 米"]
  ];
  const label = {human:"人类", ghost:"鬼队"};
  const other = role => role === "human" ? "ghost" : "human";
  const adjacent = n => [n-3, n+3, n%3 ? n-1 : -1, n%3<2 ? n+1 : -1].filter(k=> k>=0 && k<9);
  const routes = {human:[[7,4,5,2],[3,0,1,4],[7,8,5,4]],ghost:[[1,4,3,6],[5,4,7,6],[1,0,3,4]]};
  function start(side, seed = 0) {
    return { side, route:routes[other(side)][seed % 3], step:0, phase:"move",
      human:[6], ghost:[2], points:{human:0,ghost:0}, message:"" };
  }
  function finish(state, capture) {
    state.phase = "ended";
    state.capture = capture;
    const {human, ghost} = state.points;
    state.winner = capture || ghost>human ? "ghost" : human>ghost ? "human" : "tie";
  }
  function advance(state) {
    state.step++;
    if (state.step === 4) finish(state, false);
    else state.phase = "move";
  }
  function move(state, to) {
    const side = state.side, rival = other(side), destination = state.route[state.step];
    if (state.phase !== "move" || !adjacent(state[side].at(-1)).includes(to)) return;
    const revisit = state[side].includes(to);
    state[side].push(to);
    state[rival].push(destination);
    if (to === destination) {
      state.phase = "review";
      state.message = "双方在" + sites[to][0] + "相遇，鬼队已上报抓捕。";
      return;
    }
    state.points[rival]++;
    if (revisit) {
      state.message = "回到经过的路口，没有新任务。对方得 1 分。";
      advance(state);
    } else {
      state.phase = "quiz";
    }
  }
  function answer(state, correct) {
    if (state.phase !== "quiz") return;
    const site = sites[state[state.side].at(-1)];
    if (correct) state.points[state.side] += site[1];
    state.message = (correct ? "任务通过，你得 " + site[1] + " 分。" : "正确答案是「" + site[3] + "」，本轮未得分。") + "对方得 1 分。";
    advance(state);
  }
  function confirm(state) {
    if (state.phase === "review") finish(state, true);
  }
  if (typeof module !== "undefined" && module.exports) {
    module.exports = {start, move, answer, confirm, adjacent, sites};
    return;
  }
  const $ = id => document.getElementById(id);
  const modal = $("demo"), turn = $("turn");
  const coords = i => [[19.5,50,80.4][i%3], [18.8,50,82.3][Math.floor(i/3)]];
  let state, seed=0;
  function el(tag,text,cls) {
    const node=document.createElement(tag);
    if(text) node.textContent=text;
    if(cls) node.className=cls;
    return node;
  }
  function drawBoard() {
    const trail = $("trails");
    trail.replaceChildren();
    const line = (path, style) => {
      const stroke=document.createElementNS("http://www.w3.org/2000/svg","path");
      stroke.setAttribute("d","M"+path.map(i=>coords(i).join(" ")).join(" L"));
      stroke.setAttribute("class",style);
      trail.append(stroke);
    };
    for(const role of ["ghost","human"]) line(state[role],role+"-trail");
    const side=state.side, rival=other(side);
    const forecast=state.phase==="move" ? state.route[state.step] : -1;
    if (forecast>=0) line([state[rival].at(-1),forecast],rival+"-trail forecast");
    const moves=state.phase==="move" ? adjacent(state[side].at(-1)) : [];
    const board=$("crossings");
    board.replaceChildren();
    sites.forEach(([name,value], id) => {
      const actor = state.ghost.at(-1)===id ? "ghost" : state.human.at(-1)===id ? "human" : "";
      const allowed = moves.includes(id);
      const point = el(allowed?"button":"div",null,"crossing");
      const [x,y]=coords(id);
      point.style.left=x+"%";
      point.style.top=y+"%";
      const reward=state[side].includes(id)?0:value;
      let desc = name + "，" + reward + " 分";
      if(actor) {
        point.dataset.actor=actor;
        point.innerHTML='<svg aria-hidden="true"><use href="#'+(actor==="ghost"?"ghost":"runner")+'"/></svg>';
        desc = label[actor]+(actor===side?"（你）":"")+"，"+name;
        point.append(el("em",state.human.at(-1)===state.ghost.at(-1)?"相遇":actor===side?"你":label[actor]));
      } else {
        point.textContent=reward?"+"+reward:"·";
        if (id===forecast) {
          point.append(el("em","对手下一站"));desc+="，对手下一站";
        }
      }
      if(allowed) point.onclick=()=>{move(state,id);render();};
      else point.setAttribute("role","img");
      point.title=desc;
      point.setAttribute("aria-label",(allowed?"前往":"")+desc);
      board.append(point);
    });
  }
  function render() {
    $("score-ghost").textContent=state.points.ghost;
    $("score-human").textContent=state.points.human;
    $("clock").textContent=state.phase==="ended" && state.capture || state.phase==="review" ?
      "0"+(3-state.step)+":00" : "0"+(4-state.step)+":00";
    drawBoard();
    turn.replaceChildren();
    const add=(tag,text,cls)=>{const node=el(tag,text,cls);turn.append(node);return node;};
    const button=(text,action,primary=false)=>{
      const b=add("button",text,"action "+(primary?"primary":"outline"));b.onclick=action;
    };
    const title=add("h3");
    const side=state.side, site=sites[state[side].at(-1)];
    if(state.phase==="move") {
      title.textContent="你是"+label[side]+" · 第 "+(state.step+1)+" / 4 轮";
      if(state.message) add("p",state.message,"message");
      add("p","点亮起的路口前进，答对得分。每走一步，比赛钟走 1 分钟。");
      add("p","对手将去"+sites[state.route[state.step]][0]+"。"+(side==="human"?"别和鬼走到同一路口。":"同一路口相遇，就能上报抓捕。"),"message");
      add("p","无人被抓，4 轮后比总分。");
    } else if(state.phase==="quiz") {
      title.textContent=site[0]+" · "+site[1]+" 分";
      add("p",site[2]);
      const order = Math.random()<.5 ? [3,4] : [4,3];
      order.forEach(i=>button(site[i],()=>{answer(state,i===3);render();}));
    } else if(state.phase==="review") {
      title.textContent="抓捕待核查";
      add("p",state.message);
      add("p",state.step===3?"已到点，比分冻结。先核查到点前的抓捕报告。":"主持人确认这次抓捕后，鬼队立即获胜。");
      button("查看模拟裁判判定",()=>{confirm(state);render();},true);
    } else {
      title.textContent=state.winner==="tie"?"平局":label[state.winner]+"获胜";
      add("p",state.capture?"模拟裁判确认了"+site[0]+"的抓捕。整局立即结束，比分不再影响胜负。":state.message,"message");
      if(!state.capture) add("p","时间到，无人被抓。"+(state.winner==="tie"?"两队得分相同。":"按两队总分决胜。"));
      button("下载客户端",()=>{modal.close();location.hash="download";$("download").scrollIntoView({block:"start"});},true);
      button("再玩一局",()=>open(side));
    }
    title.tabIndex=-1;
    title.focus({preventScroll:true});
    $("switch-side").textContent="换成"+label[other(side)]+"重玩";
    if (modal.scrollHeight>modal.clientHeight) modal.scrollTop=state.phase==="move"?0:modal.scrollHeight;
  }
  function open(role) {
    state=start(role,seed++);
    if(!modal.open) modal.showModal();
    render();
    if(state.step===0) $("demo-title").focus({preventScroll:true});
  }
  $("switch-side").onclick=()=>open(other(state.side));
  document.querySelectorAll("[data-play]").forEach(b=>b.addEventListener("click",()=>open(b.dataset.play)));
})();
