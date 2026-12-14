import assert from "node:assert/strict";
import { getEventListeners } from "node:events";
import { test } from "node:test";

import { GateBusyError, GatePool, SerialGate } from "./limit.js";

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

test("串行：并发峰值始终为 1", async () => {
  const gate = new SerialGate(1, 8);
  let active = 0;
  let peak = 0;
  const task = async () => {
    active++;
    peak = Math.max(peak, active);
    await sleep(10);
    active--;
  };
  await Promise.all([gate.run(task), gate.run(task), gate.run(task)]);
  assert.equal(peak, 1);
  assert.equal(gate.activeCount, 0);
});

test("maxConcurrent=2 时允许两个并行", async () => {
  const gate = new SerialGate(2, 8);
  let active = 0;
  let peak = 0;
  const task = async () => {
    active++;
    peak = Math.max(peak, active);
    await sleep(15);
    active--;
  };
  await Promise.all([gate.run(task), gate.run(task), gate.run(task), gate.run(task)]);
  assert.equal(peak, 2);
});

test("队列满 → GateBusyError（而不是无界排队）", async () => {
  const gate = new SerialGate(1, 1);
  const slow = () => sleep(50);
  const p1 = gate.run(slow);
  const p2 = gate.run(slow);
  await assert.rejects(
    () => gate.run(slow),
    (e: unknown) => e instanceof GateBusyError && e.code === "GATE_BUSY",
  );
  await Promise.all([p1, p2]);
  assert.equal(gate.activeCount, 0);
});

test("任务抛错也会释放槽位", async () => {
  const gate = new SerialGate(1, 1);
  await assert.rejects(() =>
    gate.run(async () => {
      throw new Error("boom");
    }),
  );
  assert.equal(await gate.run(async () => 42), 42);
});

test("acquireSlot 重复调用释放函数只释放一次", async () => {
  const gate = new SerialGate(1, 1);
  const release = await gate.acquireSlot();
  assert.equal(gate.activeCount, 1);
  release();
  release();
  assert.equal(gate.activeCount, 0);
});

test("B49: aborting a queued waiter frees capacity and preserves FIFO", async () => {
  const pool = new GatePool(1, 3);
  const gate = pool.gateFor("model");
  const releaseA = await pool.acquireSlot("model");
  const first = pool.acquireSlot("model");
  const canceled = new AbortController();
  const aborted = pool.acquireSlot("model", undefined, canceled.signal);
  const third = pool.acquireSlot("model");
  assert.equal(gate.queuedCount, 3);
  assert.equal(getEventListeners(canceled.signal, "abort").length, 1);
  await assert.rejects(pool.acquireSlot("model"), GateBusyError);

  const rejection = assert.rejects(aborted, { name: "AbortError" });
  canceled.abort();
  assert.equal(gate.activeCount, 1);
  assert.equal(gate.queuedCount, 2);
  assert.equal(getEventListeners(canceled.signal, "abort").length, 0);
  const fourth = pool.acquireSlot("model");
  assert.equal(gate.queuedCount, 3);
  await rejection;

  releaseA();
  const releaseFirst = await first;
  assert.equal(gate.queuedCount, 2);
  releaseFirst();
  const releaseThird = await third;
  assert.equal(gate.queuedCount, 1);
  releaseThird();
  (await fourth)();
  assert.equal(gate.queuedCount, 0);
  assert.equal(gate.activeCount, 0);
});

test("B49: an already aborted signal consumes no slot or queue capacity", async () => {
  const gate = new SerialGate(1, 1);
  const signal = AbortSignal.abort();
  await assert.rejects(gate.acquireSlot(signal), { name: "AbortError" });
  assert.equal(gate.activeCount, 0);
  assert.equal(gate.queuedCount, 0);
});

test("B49: abort after grant leaves the slot with the recipient until released", async () => {
  const gate = new SerialGate(1, 2);
  const releaseA = await gate.acquireSlot();
  const controller = new AbortController();
  const b = gate.acquireSlot(controller.signal);
  const c = gate.acquireSlot();

  releaseA(); // Grant B synchronously, then abort before its awaiting caller resumes.
  assert.equal(getEventListeners(controller.signal, "abort").length, 0);
  controller.abort();
  const releaseB = await b;
  assert.equal(gate.activeCount, 1);
  assert.equal(gate.queuedCount, 1);
  releaseB();
  releaseB();
  const releaseC = await c;
  assert.equal(gate.activeCount, 1);
  assert.equal(gate.queuedCount, 0);
  releaseC();
  assert.equal(gate.activeCount, 0);
});

test("B49: release during abort dispatch skips the canceled queue head", async () => {
  const gate = new SerialGate(1, 2);
  const releaseA = await gate.acquireSlot();
  const controller = new AbortController();
  controller.signal.addEventListener("abort", releaseA, { once: true });
  const b = gate.acquireSlot(controller.signal);
  const c = gate.acquireSlot();

  const rejection = assert.rejects(b, { name: "AbortError" });
  controller.abort();
  await rejection;
  assert.equal(getEventListeners(controller.signal, "abort").length, 0);
  (await c)();
  assert.equal(gate.activeCount, 0);
  assert.equal(gate.queuedCount, 0);
});

test("GatePool：不同 key 并行，同一 key 串行", async () => {
  const pool = new GatePool(1, 8);
  let activeA = 0;
  let peakA = 0;
  let overlap = 0; // a 与 b 同时运行的采样计数
  const taskA = async () => {
    activeA++;
    peakA = Math.max(peakA, activeA);
    await sleep(20);
    activeA--;
  };
  const taskB = async () => {
    if (activeA > 0) overlap++;
    await sleep(20);
  };
  await Promise.all([
    pool.gateFor("a").run(taskA),
    pool.gateFor("a").run(taskA),
    pool.gateFor("b").run(taskB),
  ]);
  assert.equal(peakA, 1, "同一 key 必须串行");
  assert.ok(overlap > 0, "不同 key 应并行");
});

test("GatePool：同一 key 的排队上限独立生效", async () => {
  const pool = new GatePool(1, 1);
  const slow = () => sleep(50);
  const p1 = pool.gateFor("a").run(slow);
  const p2 = pool.gateFor("a").run(slow);
  await assert.rejects(() => pool.gateFor("a").run(slow), GateBusyError);
  // key b 的闸不受 a 排队满影响
  assert.equal(await pool.gateFor("b").run(async () => 7), 7);
  await Promise.all([p1, p2]);
});

test("GatePool：同一 key 返回同一个闸实例", () => {
  const pool = new GatePool();
  assert.equal(pool.gateFor("x"), pool.gateFor("x"));
  assert.notEqual(pool.gateFor("x"), pool.gateFor("y"));
});

test("GatePool：按 key 下发并发上限（2026-12 模型配置 maxConcurrent）", async () => {
  const pool = new GatePool(1, 8);
  let active = 0;
  let peak = 0;
  const task = async () => {
    active++;
    peak = Math.max(peak, active);
    await sleep(20);
    active--;
  };
  // 默认（不下发）仍串行
  await Promise.all([pool.acquireSlot("m").then((r) => task().finally(r)),
    pool.acquireSlot("m").then((r) => task().finally(r))]);
  assert.equal(peak, 1, "缺省 maxConcurrent=1 必须串行");
  // 下发 3：同一 key 也允许并行（闸空闲时换闸生效）
  await Promise.all([
    pool.acquireSlot("m", 3).then((r) => task().finally(r)),
    pool.acquireSlot("m", 3).then((r) => task().finally(r)),
    pool.acquireSlot("m", 3).then((r) => task().finally(r)),
  ]);
  assert.ok(peak > 1, "maxConcurrent=3 时多会话应并发");
  assert.ok(peak <= 3, "但不得超过上限");
});

test("GatePool：上限变更时旧闸在跑则沿用旧闸，空闲后换新上限", async () => {
  const pool = new GatePool(1, 8);
  const gate1 = pool.gateFor("m", 1);
  const release = await gate1.acquireSlot(); // 旧闸占用中
  assert.equal(pool.gateFor("m", 4), gate1, "在跑的旧闸不被替换");
  release();
  const gate2 = pool.gateFor("m", 4);
  assert.notEqual(gate2, gate1, "空闲后换用新上限的闸");
  assert.equal(gate2.maxConcurrency, 4);
});
