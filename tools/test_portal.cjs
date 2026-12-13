const assert = require("node:assert/strict");
const test = require("node:test");
const { start, move, answer, confirm, adjacent } = require("../server/portal/assets/chase.js");

const neighbors = [
  [1, 3], [0, 2, 4], [1, 5],
  [0, 4, 6], [1, 3, 5, 7], [2, 4, 8],
  [3, 7], [4, 6, 8], [5, 7]
];

test("街区只允许相邻路口，左右边缘不会绕到另一行", () => {
  neighbors.forEach((expected, crossing) => {
    assert.deepEqual(adjacent(crossing).sort((a, b) => a - b), expected);
  });
});

function follow(state, actions) {
  for (const action of actions) {
    if (typeof action === "boolean") {
      assert.equal(state.phase, "quiz");
      answer(state, action);
    } else {
      assert.equal(state.phase, "move");
      assert.ok(neighbors[state[state.side].at(-1)].includes(action));
      move(state, action);
    }
  }
  return state;
}

function assertFrozen(state) {
  const settled = structuredClone(state);
  move(state, neighbors[state[state.side].at(-1)][0]);
  answer(state, true);
  confirm(state);
  assert.deepEqual(state, settled);
}

for (const side of ["human", "ghost"]) {
  for (const seed of [0, 1, 2]) {
    test(`${side} 路线 ${seed + 1}可达积分胜负、平局与抓捕`, () => {
      const initial = start(side, seed);
      const rival = side === "human" ? "ghost" : "human";
      const outcomes = new Set();
      assert.equal(initial.route.length, 4);
      let previous = initial[rival][0];
      for (const destination of initial.route) {
        assert.ok(neighbors[previous].includes(destination), `对手不能从 ${previous} 跳到 ${destination}`);
        previous = destination;
      }

      function explore(state, actions) {
        const trace = `操作序列 ${JSON.stringify(actions)}`;
        if (state.phase === "review") {
          assert.equal(state.human.at(-1), state.ghost.at(-1), trace);
          assert.equal(state.winner, undefined, trace);
          assert.ok(state.step >= 0 && state.step < 4, trace);
          confirm(state);
          assert.equal(state.phase, "ended", trace);
          assert.equal(state.capture, true, trace);
          assert.equal(state.winner, "ghost", trace);
          outcomes.add("capture");
          return;
        }
        if (state.phase === "ended") {
          assert.equal(state.step, 4, trace);
          assert.equal(state.capture, false, trace);
          assert.equal(state.points[rival], 4, trace);
          const { human, ghost } = state.points;
          assert.equal(state.winner, human === ghost ? "tie" : human > ghost ? "human" : "ghost", trace);
          outcomes.add(state.winner);
          return;
        }
        assert.ok(state.step >= 0 && state.step < 4, trace);
        if (state.phase === "quiz") {
          for (const correct of [false, true]) {
            explore(follow(structuredClone(state), [correct]), [...actions, correct]);
          }
          return;
        }
        assert.equal(state.phase, "move", trace);
        for (const destination of neighbors[state[side].at(-1)]) {
          explore(follow(structuredClone(state), [destination]), [...actions, destination]);
        }
      }

      explore(initial, []);
      assert.deepEqual(outcomes, new Set(["human", "ghost", "tie", "capture"]));
    });
  }
}

test("先移动再答题，第四轮答完按积分结算", () => {
  const state = start("human", 0);
  const initial = structuredClone(state);
  move(state, 4);
  answer(state, true);
  confirm(state);
  assert.deepEqual(state, initial);

  follow(state, [3]);
  assert.equal(state.phase, "quiz");
  assert.equal(state.step, 0);
  assert.deepEqual(state.points, { human: 0, ghost: 1 });
  const question = structuredClone(state);
  move(state, 0);
  confirm(state);
  assert.deepEqual(state, question);

  follow(state, [true]);
  assert.equal(state.phase, "move");
  assert.equal(state.step, 1);
  const firstTurn = structuredClone(state);
  answer(state, true);
  assert.deepEqual(state, firstTurn);
  follow(state, [6]);
  assert.equal(state.phase, "move");
  assert.equal(state.step, 2);
  assert.deepEqual(state.points, { human: 1, ghost: 2 });

  follow(state, [7, true, 8]);
  assert.equal(state.phase, "quiz");
  assert.equal(state.step, 3);
  assert.equal(state.winner, undefined);
  assert.deepEqual(state.points, { human: 2, ghost: 4 });
  follow(state, [true]);
  assert.equal(state.phase, "ended");
  assert.equal(state.step, 4);
  assert.equal(state.winner, "tie");
  assert.deepEqual(state.points, { human: 4, ghost: 4 });
  assertFrozen(state);
});

test("答错不得分，返回已答过的路口不会再次发题或给分", () => {
  const state = follow(start("human", 1), [3, true, 0, false]);
  assert.equal(state.step, 2);
  assert.deepEqual(state.points, { human: 1, ghost: 2 });
  follow(state, [3]);
  assert.equal(state.phase, "move");
  assert.equal(state.step, 3);
  answer(state, true);
  assert.deepEqual(state.points, { human: 1, ghost: 3 });
  follow(state, [0]);
  assert.equal(state.phase, "ended");
  assert.deepEqual(state.points, { human: 1, ghost: 4 });
});

test("末轮人类领先时仍先等裁判，确认抓捕后鬼队一次性获胜", () => {
  const state = follow(start("human", 2), [3, true, 4, true, 1, true]);
  assert.equal(state.step, 3);
  assert.deepEqual(state.points, { human: 5, ghost: 3 });
  follow(state, [4]);
  assert.equal(state.phase, "review");
  assert.equal(state.step, 3);
  assert.equal(state.winner, undefined);
  assert.deepEqual(state.points, { human: 5, ghost: 3 });
  const pending = structuredClone(state);
  move(state, 1);
  answer(state, true);
  assert.deepEqual(state, pending);

  confirm(state);
  assert.equal(state.phase, "ended");
  assert.equal(state.capture, true);
  assert.equal(state.winner, "ghost");
  assert.deepEqual(state.points, pending.points);
  assertFrozen(state);
});

const { roomCode, validate } = require("../server/portal/assets/portal.js");
const catalog = require("../server/catalog.json");
const builtIns = require("../server/portal/presets.json");
const ids = new Set(catalog.map(card => card.id));

test("组局预设使用和主持台相同的内置任务，允许先不开任务", () => {
  assert.equal(ids.size, 52);
  for (const p of builtIns) assert.deepEqual(validate(structuredClone(p), ids), p);
  for (const taskIds of [[], Array.from(ids)]) {
    const p = { ...builtIns[0], taskIds };
    assert.deepEqual(validate(p, ids), p);
  }
});

test("不导入密钥、位置、未知任务或不合法的组局参数", () => {
  const invalid = [
    { version: 2 }, { name: " " }, { name: "X\nY" }, { name: "鬼".repeat(61) },
    { durationMinutes: 0 }, { durationMinutes: 721 }, { durationMinutes: 1.5 },
    { ghostCount: 0 }, { ghostCount: 50 }, { ghostCount: true },
    { locationMode: "always" }, { secret: "fake" }, { positions: [] },
    { taskIds: ["t01", "t01"] }, { taskIds: ["t53"] }, { taskIds: null }
  ];
  for (const patch of invalid) assert.throws(() => validate({ ...builtIns[0], ...patch }, ids));
});

test("房间码和官方邀请入口相互兼容，拒绝外站、重复参数和混淆字符", () => {
  for (const value of ["abc234", "ghosttag://join?room=Abc234", "https://ghost.insetext.com/join?room=ABC234",
    "https://insetext.com/ghost/?room=ABC234", "https://insetext.com/ghost/#join=abc234"]) {
    assert.equal(roomCode(value), "ABC234");
  }
  for (const value of ["ABC0IO", "ABC123", "ABC234X", "https://example.org/ghost/#join=ABC234",
    "https://insetext.com/ghost/?room=ABC234#join=BBB234", "https://user@insetext.com/ghost/#join=ABC234",
    "ghosttag://join?room=ABC234&room=BBB234", "ghosttag://join?room=ABC234&server=other"]) {
    assert.equal(roomCode(value), "");
  }
});
