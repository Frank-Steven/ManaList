import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { request, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { Ajv2020 } from "ajv/dist/2020.js";

import { PairingManager } from "./auth.js";
import { readSharedJson } from "./registry.js";
import { createServer } from "./server.js";
import { ModelManager, type ModelListEntry } from "./models.js";
import type { Config } from "./config.js";
import type { ChatOptions, ProviderChatMessage } from "./ai/provider.js";
import type { ChatEvent } from "./types.js";

// v3 路由测试：/v1/models、/v1/models/reload、/v1/chat（mock provider），
// 以及 /v1/process 已删除（404）。
const dataDir = mkdtempSync(path.join(os.tmpdir(), "linkmodel-chat-"));
let server: ReturnType<typeof createServer>;
let base = "";
const pairing = new PairingManager(dataDir);

let config: Config = {
  host: "127.0.0.1",
  port: 0,
  models: [
    // B11/B10：图片门禁按模型能力判定，mock-chat 不在已知视觉模型表里，
    // 这里显式声明 vision: true —— 本文件的「图片附件 → content parts」用例
    // 测的正是「显式支持时才内联图片」的语义，而不是放宽门禁。
    { id: "mock-1", name: "Mock", provider: "mock", baseUrl: "", model: "mock-chat", vision: true },
    { id: "dead", name: "Dead", provider: "openai-compat", baseUrl: "http://127.0.0.1:9/v1", model: "x" },
  ],
  defaultModelId: "mock-1",
};

const models = new ModelManager(() => config, 500);
const auth = () => ({ Authorization: `Bearer ${pairing.token}` });

before(async () => {
  server = createServer({
    host: "127.0.0.1",
    port: 0,
    pairing,
    models,
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const addr = server.address() as AddressInfo;
  base = `http://127.0.0.1:${addr.port}`;
});

after(async () => {
  await new Promise<void>((resolve) => server.close(() => resolve()));
  rmSync(dataDir, { recursive: true, force: true });
});

test("GET /v1/models 无认证 → 401", async () => {
  const res = await fetch(`${base}/v1/models`);
  assert.equal(res.status, 401);
});

test("GET /v1/models 返回列表 + 逐模型连通性", async () => {
  const res = await fetch(`${base}/v1/models`, { headers: auth() });
  assert.equal(res.status, 200);
  const body = (await res.json()) as { defaultModelId: string; models: ModelListEntry[] };
  assert.equal(body.defaultModelId, "mock-1");
  assert.equal(body.models.length, 2);
  const mock = body.models.find((m) => m.id === "mock-1")!;
  assert.equal(mock.reachable, true);
  assert.equal(mock.provider, "mock");
  const dead = body.models.find((m) => m.id === "dead")!;
  assert.equal(dead.reachable, false);
  // 密钥相关字段不外泄之外的配置字段照常返回
  assert.equal(typeof mock.checkedAt, "number");
});

test("POST /v1/models/reload 重载配置", async () => {
  config = { ...config, models: [config.models[0]] };
  const res = await fetch(`${base}/v1/models/reload`, { method: "POST", headers: auth() });
  assert.equal(res.status, 200);
  const body = (await res.json()) as { models: ModelListEntry[] };
  assert.equal(body.models.length, 1);
  // 还原，避免影响后续用例
  config = { ...config, models: [...config.models, { id: "dead", name: "Dead", provider: "openai-compat", baseUrl: "http://127.0.0.1:9/v1", model: "x" }] };
  await fetch(`${base}/v1/models/reload`, { method: "POST", headers: auth() });
});

test("POST /v1/chat 无认证 → 401", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({}),
  });
  assert.equal(res.status, 401);
});

test("POST /v1/chat 请求体不合 schema → 400", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    // 缺必填的 conversationId
    body: JSON.stringify({ messages: [{ role: "user", content: "hi" }], stream: true }),
  });
  assert.equal(res.status, 400);
  const body = (await res.json()) as { error: string };
  assert.match(body.error, /invalid chat request/);
});

test("POST /v1/chat 未知 modelConfigId → 400", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c1",
      messages: [{ role: "user", content: "hi" }],
      modelConfigId: "nope",
      stream: true,
    }),
  });
  assert.equal(res.status, 400);
  assert.match(((await res.json()) as { error: string }).error, /未知模型配置/);
});

const ajv = new Ajv2020({ allErrors: true, strict: false, validateFormats: false });
const validateChatEvent = ajv.compile(readSharedJson("schemas/chat-response.schema.json") as object);

/** 读取 SSE 并逐条按共享响应契约校验。 */
async function readSse(res: Response): Promise<ChatEvent[]> {
  const text = await res.text();
  return text
    .split("\n")
    .filter((l) => l.startsWith("data: "))
    .map((l) => {
      const event: unknown = JSON.parse(l.slice(6));
      assert.ok(validateChatEvent(event), ajv.errorsText(validateChatEvent.errors));
      return event as ChatEvent;
    });
}

test("POST /v1/chat（mock）：SSE 逐条 token_delta，done 收尾", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c1",
      messages: [
        { role: "user", content: "帮我整理一下今天的通知" },
        { role: "assistant", content: "好的" },
        { role: "tool", content: "已创建任务" },
        { role: "user", content: "继续" },
      ],
      attachments: [{ type: "note", id: "n1", content: "[#note:购物清单]\n牛奶、鸡蛋" }],
      stream: true,
    }),
  });
  assert.equal(res.status, 200);
  assert.match(res.headers.get("content-type") ?? "", /text\/event-stream/);
  const events = await readSse(res);
  const tokens = events.filter((e) => e.type === "token_delta");
  assert.ok(tokens.length > 1, "mock 应按多段流式输出");
  const full = tokens.map((t) => (t as { delta: string }).delta).join("");
  assert.match(full, /mock 回复/);
  assert.match(full, /继续/, "末条用户消息应被回显");
  assert.deepEqual(events.at(-1), { type: "done" });
  assert.ok(!events.some((e) => e.type === "error"));
});

test("POST /v1/chat（mock）：图片附件 → content parts，回复带图像计数", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c-img",
      messages: [{ role: "user", content: "这张图里有什么" }],
      attachments: [
        {
          type: "file",
          id: "f1",
          content: "[#file:照片.png]（image/png）\n[图像已内联：640×480 PNG]",
          mimeType: "image/png",
          dataBase64: "aGVsbG8=", // 内容不解码，仅透传
        },
      ],
      stream: true,
    }),
  });
  assert.equal(res.status, 200);
  const events = await readSse(res);
  const full = events
    .filter((e) => e.type === "token_delta")
    .map((t) => (t as { delta: string }).delta)
    .join("");
  assert.match(full, /含 1 张图片/, "含 dataBase64 的附件应组装为图像块");
  assert.deepEqual(events.at(-1), { type: "done" });
});

test("POST /v1/chat 缺省 modelConfigId 走默认模型", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c2",
      messages: [{ role: "user", content: "hi" }],
      stream: true,
    }),
  });
  assert.equal(res.status, 200);
  const events = await readSse(res);
  assert.deepEqual(events.at(-1), { type: "done" });
});

test("POST /v1/chat 路由到不可达模型 → SSE error 事件（HTTP 仍 200）", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c3",
      messages: [{ role: "user", content: "hi" }],
      modelConfigId: "dead",
      stream: true,
    }),
  });
  assert.equal(res.status, 200);
  const events = await readSse(res);
  assert.equal(events.at(-1)?.type, "error");
});

// B36：上游失败时 error 事件必须可操作——手机端要能看出「哪个模型 / 哪个 baseUrl」。
test("B36 /v1/chat 上游失败 → error 文本含模型 id 与 baseUrl", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c3b",
      messages: [{ role: "user", content: "hi" }],
      modelConfigId: "dead",
      stream: true,
    }),
  });
  assert.equal(res.status, 200);
  const events = await readSse(res);
  const last = events.at(-1);
  assert.equal(last?.type, "error");
  const text = (last as { type: "error"; error: string }).error;
  // 固定格式：模型调用失败：<modelId>（<provider> <baseUrl>）— <原始错误>
  assert.match(text, /^模型调用失败：dead（openai-compat http:\/\/127\.0\.0\.1:9\/v1）— /);
  assert.ok(text.includes("dead"), "必须点名模型 id");
  assert.ok(text.includes("http://127.0.0.1:9/v1"), "必须点名上游 baseUrl");
});

test("旧 POST /v1/process 已删除 → 404", async () => {
  const res = await fetch(`${base}/v1/process`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({ messages: [{ id: "1", title: "t" }] }),
  });
  assert.equal(res.status, 404);
});

// ---- B12：桌面旧 vision 配置兼容（真实 HTTP + mock 上游）----
//
// 旧配置把默认值直接写成 vision:false，于是「未配置」被当成「用户关闭」，
// 已知支持视觉的模型（deepseek-flash 等）图片被误剥。这组用例从 /v1/chat 入口
// 一路到 provider 出口证明：旧 false 的已知模型重新发图、旧 true 保留、显式 false 严格关闭。
test("B12 旧 vision 配置：true 保留 / false 无 explicit 走能力表 / 显式 false 关闭", async () => {
  const saved = config;
  config = {
    ...config,
    models: [
      // 旧 true、无 visionExplicit、模型名未知 → 仍应发图
      { id: "legacy-true", name: "LegacyTrue", provider: "mock", baseUrl: "", model: "some-unknown-model", vision: true },
      // 旧 false、无 visionExplicit + 已知视觉模型 → 按未配置走能力表 → 发图（B12 核心）
      { id: "legacy-false", name: "LegacyFalse", provider: "mock", baseUrl: "", model: "deepseek-flash", vision: false },
      // 显式关闭 → 严格不发图
      { id: "explicit-off", name: "ExplicitOff", provider: "mock", baseUrl: "", model: "deepseek-flash", vision: false, visionExplicit: true },
      // 未配置 + 未知模型 → 安全默认不发图
      { id: "unknown-auto", name: "UnknownAuto", provider: "mock", baseUrl: "", model: "gpt-4o" },
    ],
    defaultModelId: "legacy-true",
  };
  await fetch(`${base}/v1/models/reload`, { method: "POST", headers: auth() });

  const replyOf = async (modelConfigId: string): Promise<string> => {
    const res = await fetch(`${base}/v1/chat`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...auth() },
      body: JSON.stringify({
        conversationId: `c-${modelConfigId}`,
        modelConfigId,
        messages: [{ role: "user", content: "这张图里有什么" }],
        attachments: [
          {
            type: "file",
            id: "f1",
            content: "[#file:照片.png]（image/png）",
            mimeType: "image/png",
            dataBase64: "aGVsbG8=",
          },
        ],
        stream: true,
      }),
    });
    assert.equal(res.status, 200);
    const events = await readSse(res);
    return events
      .filter((e) => e.type === "token_delta")
      .map((t) => (t as { delta: string }).delta)
      .join("");
  };

  assert.match(
    await replyOf("legacy-true"),
    /含 1 张图片/,
    "旧 vision:true（无 explicit）即使模型名未知也必须发图",
  );
  assert.match(
    await replyOf("legacy-false"),
    /含 1 张图片/,
    "B12 核心：旧 vision:false（无 explicit）+ 已知视觉模型 → 走能力表支持并发图",
  );
  assert.doesNotMatch(
    await replyOf("explicit-off"),
    /含 \d+ 张图片/,
    "显式 visionExplicit:true + false 必须严格关闭",
  );
  assert.doesNotMatch(
    await replyOf("unknown-auto"),
    /含 \d+ 张图片/,
    "未配置 + 未知模型保持安全默认（不发图）",
  );

  // 复原配置，避免影响其它用例顺序
  config = saved;
  await fetch(`${base}/v1/models/reload`, { method: "POST", headers: auth() });
});
// ---- F40（2026-11-13）：/v1/chat 透传真实 usage ----
//
// 用本地 mock 上游充当「返回 usage 的 OpenAI 兼容端点」，验证 usage 帧**紧跟 done 之前**；
// 同时验证不返回 usage 的 provider（mock）根本不产生 usage 帧（旧手机端解析不受影响）。
test("F40 /v1/chat：上游给 usage → SSE 在 done 之前发 usage 帧", async () => {
  const http = await import("node:http");
  const upstream = http.createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.write(`data: ${JSON.stringify({ choices: [{ delta: { reasoning_content: "先理解问题" } }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ choices: [{ delta: { content: "你好" } }] })}\n\n`);
      res.write(
        `data: ${JSON.stringify({
          choices: [],
          usage: { prompt_tokens: 200, completion_tokens: 40, total_tokens: 240 },
        })}\n\n`,
      );
      res.write("data: [DONE]\n\n");
      res.end();
    });
  });
  await new Promise<void>((done) => upstream.listen(0, "127.0.0.1", () => done()));
  const addr = upstream.address() as AddressInfo;

  const saved = config;
  config = {
    ...config,
    models: [
      ...config.models,
      {
        id: "usage-up",
        name: "UsageUp",
        provider: "openai-compat",
        baseUrl: `http://127.0.0.1:${addr.port}/v1`,
        model: "m",
      },
    ],
    defaultModelId: "mock-1",
  };
  try {
    await fetch(`${base}/v1/models/reload`, { method: "POST", headers: auth() });
    const res = await fetch(`${base}/v1/chat`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...auth() },
      body: JSON.stringify({
        conversationId: "c-usage",
        modelConfigId: "usage-up",
        messages: [{ role: "user", content: "hi" }],
        stream: true,
      }),
    });
    assert.equal(res.status, 200);
    const events = await readSse(res);
    assert.equal(events.at(-1)?.type, "done", "done 必须是最后一个事件");
    const last = events.at(-2) as {
      type: string;
      promptTokens?: number;
      completionTokens?: number;
      totalTokens?: number;
    };
    assert.equal(last.type, "usage", "usage 帧必须紧跟 done 之前");
    assert.deepEqual(events.find((event) => event.type === "reasoning_delta"), {
      type: "reasoning_delta",
      delta: "先理解问题",
    });
    assert.equal(last.promptTokens, 200);
    assert.equal(last.completionTokens, 40);
    assert.equal(last.totalTokens, 240);
    // usage 不得混进正文
    const full = events
      .filter((e) => e.type === "token_delta")
      .map((t) => (t as { delta: string }).delta)
      .join("");
    assert.equal(full, "你好");
  } finally {
    config = saved;
    await fetch(`${base}/v1/models/reload`, { method: "POST", headers: auth() });
    await new Promise<void>((done) => upstream.close(() => done()));
  }
});

test("F40 mock provider 不给 usage → 完全不出现 usage 帧（向后兼容）", async () => {
  const res = await fetch(`${base}/v1/chat`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "c-no-usage",
      messages: [{ role: "user", content: "hi" }],
      stream: true,
    }),
  });
  assert.equal(res.status, 200);
  const events = await readSse(res);
  assert.equal(events.some((e) => e.type === "usage"), false, "无 usage 时不得出现 usage 帧");
  assert.deepEqual(events.at(-1), { type: "done" });
});

test("B49 /v1/chat: a disconnected B never starts while A holds the slot and C follows", { timeout: 5000 }, async (t) => {
  const provider = models.providerFor("mock-1");
  assert.ok(provider);
  let finishA!: () => void;
  const held = new Promise<void>((resolve) => {
    finishA = resolve;
  });
  const calls: string[] = [];
  t.mock.method(provider, "chat", async (messages: ProviderChatMessage[], options?: ChatOptions) => {
    const name = String(messages.at(-1)?.content);
    calls.push(name);
    if (name === "A") await held;
    options?.onToken?.(name);
    return name;
  });

  const headers = { "Content-Type": "application/json", ...auth() };
  const body = (name: string) => JSON.stringify({
    conversationId: `b49-${name}`,
    modelConfigId: "mock-1",
    messages: [{ role: "user", content: name }],
    stream: true,
  });
  const url = `${base}/v1/chat`;
  const signal = t.signal;
  const chat = (name: string) => fetch(url, { method: "POST", headers, body: body(name), signal });
  let b: ReturnType<typeof request> | undefined;
  try {
    const a = await chat("A"); // Headers are flushed while the provider is still blocked.
    assert.equal(a.status, 200);
    assert.deepEqual(calls, ["A"]);

    // Register after the route's body reader so it reaches the gate before this resolves.
    const bRead = new Promise<ServerResponse>((resolve) => {
      server.once("request", (req, res) => req.once("end", () => resolve(res)));
    });
    b = request(url, { method: "POST", headers, signal });
    b.on("error", () => {}); // ClientRequest emits an error on the intentional disconnect.
    b.end(body("B"));
    const bResponse = await bRead;
    const bClosed = once(bResponse, "close", { signal });
    assert.equal(bResponse.headersSent, false);
    b.destroy();
    await bClosed;

    const cRead = new Promise<void>((resolve) => {
      server.once("request", (req) => req.once("end", resolve));
    });
    const c = chat("C");
    await cRead;
    assert.deepEqual(calls, ["A"]);
    finishA();

    assert.deepEqual((await readSse(a)).at(-1), { type: "done" });
    const cResponse = await c;
    assert.equal(cResponse.status, 200);
    assert.deepEqual(await readSse(cResponse), [{ type: "token_delta", delta: "C" }, { type: "done" }]);
    assert.deepEqual(calls, ["A", "C"]);
  } finally {
    finishA();
    b?.destroy();
  }
});

test("B49 /v1/chat: a response setup error releases the slot", { timeout: 5000 }, async (t) => {
  const chat = () => fetch(base + "/v1/chat", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...auth() },
    body: JSON.stringify({
      conversationId: "b49-setup",
      messages: [{ role: "user", content: "hi" }],
      stream: true,
    }),
    signal: t.signal,
  });

  server.prependOnceListener("request", (_req, res) => {
    t.mock.method(res, "flushHeaders", () => {
      throw new Error("simulated SSE setup error");
    });
  });
  await assert.rejects(chat(), { message: "fetch failed" });

  const next = await chat();
  assert.equal(next.status, 200);
  assert.deepEqual((await readSse(next)).at(-1), { type: "done" });
});
