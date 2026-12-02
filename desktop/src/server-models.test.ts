import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";

import { PairingManager } from "./auth.js";
import { saveUserConfig, type Config } from "./config.js";
import { createServer } from "./server.js";
import { ModelManager } from "./models.js";

// v3.1 API 管理器回归：管理页鉴权、模型 CRUD（含 apiKey 只写/脱敏）、
// 设默认、强制探测、onChanged 持久化回调。

const dataDir = mkdtempSync(path.join(os.tmpdir(), "linkmodel-models-"));
let server: ReturnType<typeof createServer>;
let base = "";
const pairing = new PairingManager(dataDir);

let persisted: Config | null = null;
let config: Config = {
  host: "127.0.0.1",
  port: 0,
  models: [
    { id: "mock-1", name: "Mock", provider: "mock", baseUrl: "", model: "mock-chat" },
  ],
  defaultModelId: "mock-1",
};

const auth = () => ({ Authorization: `Bearer ${pairing.token}` });
const post = (url: string, body: unknown, headers: Record<string, string> = auth()) =>
  fetch(`${base}${url}`, {
    method: "POST",
    headers: { ...headers, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });

before(async () => {
  server = createServer({
    host: "127.0.0.1",
    port: 0,
    pairing,
    models: new ModelManager(() => config, 500, (cfg) => {
      persisted = JSON.parse(JSON.stringify(cfg)) as Config;
    }),
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(async () => {
  await new Promise<void>((resolve) => server.close(() => resolve()));
  rmSync(dataDir, { recursive: true, force: true });
});

test("管理页：无 token / 错 token → 401；带 token → HTML", async () => {
  assert.equal((await fetch(`${base}/`)).status, 401);
  assert.equal((await fetch(`${base}/?token=wrong`)).status, 401);
  const res = await fetch(`${base}/?token=${encodeURIComponent(pairing.token)}`);
  assert.equal(res.status, 200);
  assert.match(res.headers.get("content-type") ?? "", /text\/html/);
  assert.match(await res.text(), /API 管理/);
});

test("CRUD 无认证一律 401", async () => {
  assert.equal((await post("/v1/models", {}, {})).status, 401);
  assert.equal(
    (await fetch(`${base}/v1/models/mock-1`, { method: "DELETE" })).status,
    401,
  );
  assert.equal((await post("/v1/models/default", { id: "mock-1" }, {})).status, 401);
  assert.equal((await post("/v1/models/mock-1/probe", {}, {})).status, 401);
});

test("POST /v1/models：缺字段 400；非法 JSON 400", async () => {
  const bad = await post("/v1/models", { id: "x" });
  assert.equal(bad.status, 400);
  const notJson = await fetch(`${base}/v1/models`, {
    method: "POST",
    headers: { ...auth(), "Content-Type": "application/json" },
    body: "{oops",
  });
  assert.equal(notJson.status, 400);
});

test("新增 → 列表脱敏（无 apiKey、hasApiKey=true）→ 重名 409", async () => {
  const res = await post("/v1/models", {
    id: "cloud-1",
    name: "Cloud",
    provider: "openai-compat",
    baseUrl: "http://127.0.0.1:9/v1",
    model: "cloud-x",
    apiKey: "sk-secret-123",
  });
  assert.equal(res.status, 201);
  const body = (await res.json()) as { model: Record<string, unknown> };
  assert.equal(body.model.id, "cloud-1");
  assert.equal(body.model.hasApiKey, true);
  assert.equal("apiKey" in body.model, false, "响应绝不回传 apiKey");

  const list = (await (await fetch(`${base}/v1/models`, { headers: auth() })).json()) as {
    models: Array<Record<string, unknown>>;
  };
  const entry = list.models.find((m) => m.id === "cloud-1")!;
  assert.equal(entry.hasApiKey, true);
  assert.equal("apiKey" in entry, false);

  // 持久化回调：落盘的配置里应带 apiKey（写盘方负责 0600）
  const saved = persisted!.models.find((m) => m.id === "cloud-1")!;
  assert.equal(saved.apiKey, "sk-secret-123");

  assert.equal(
    (
      await post("/v1/models", {
        id: "cloud-1",
        name: "Dupe",
        provider: "mock",
        baseUrl: "",
        model: "mock-chat",
      })
    ).status,
    409,
  );
});

test("PUT：浅合并字段；apiKey 缺省不动、空串清除；id 不可改", async () => {
  const res = await fetch(`${base}/v1/models/cloud-1`, {
    method: "PUT",
    headers: { ...auth(), "Content-Type": "application/json" },
    body: JSON.stringify({ id: "hacked", name: "Cloud V2", vision: false, visionExplicit: true }),
  });
  assert.equal(res.status, 200);
  const body = (await res.json()) as { model: Record<string, unknown> };
  assert.equal(body.model.id, "cloud-1", "patch 里的 id 被忽略");
  assert.equal(body.model.name, "Cloud V2");
  assert.equal(body.model.visionStatus, "disabled");
  assert.equal(body.model.hasApiKey, true, "未传 apiKey = 保持不变");
  assert.equal(
    persisted!.models.find((m) => m.id === "cloud-1")!.apiKey,
    "sk-secret-123",
  );

  const cleared = await fetch(`${base}/v1/models/cloud-1`, {
    method: "PUT",
    headers: { ...auth(), "Content-Type": "application/json" },
    body: JSON.stringify({ apiKey: "" }),
  });
  const clearedBody = (await cleared.json()) as { model: Record<string, unknown> };
  assert.equal(clearedBody.model.hasApiKey, false);
  assert.equal("apiKey" in (persisted!.models.find((m) => m.id === "cloud-1")!), false);
});

test("PUT / DELETE / default / probe：未知 id 一律 404", async () => {
  for (const [method, url] of [
    ["PUT", "/v1/models/nope"],
    ["DELETE", "/v1/models/nope"],
    ["POST", "/v1/models/nope/probe"],
  ] as const) {
    const res = await fetch(`${base}${url}`, {
      method,
      headers: { ...auth(), "Content-Type": "application/json" },
      body: method === "DELETE" ? undefined : "{}",
    });
    assert.equal(res.status, 404, `${method} ${url}`);
  }
  assert.equal((await post("/v1/models/default", { id: "nope" })).status, 404);
});

test("设默认 → 删除默认后回退到剩余第一项", async () => {
  const def = await post("/v1/models/default", { id: "cloud-1" });
  assert.equal(def.status, 200);
  assert.equal(((await def.json()) as { defaultModelId: string }).defaultModelId, "cloud-1");

  const del = await fetch(`${base}/v1/models/cloud-1`, {
    method: "DELETE",
    headers: auth(),
  });
  assert.equal(del.status, 200);
  assert.equal(
    ((await del.json()) as { defaultModelId: string }).defaultModelId,
    "mock-1",
    "默认被删后回退",
  );
  assert.equal(persisted!.models.some((m) => m.id === "cloud-1"), false);
});

test("POST probe：强制探测并返回条目（mock 恒可达）", async () => {
  const res = await post("/v1/models/mock-1/probe", {});
  assert.equal(res.status, 200);
  const entry = (await res.json()) as Record<string, unknown>;
  assert.equal(entry.id, "mock-1");
  assert.equal(entry.reachable, true);
});

test("saveUserConfig：保留文件里其它键，覆盖 models/defaultModelId，0600", async () => {
  const file = path.join(dataDir, "user-config.json");
  saveUserConfig(file, config);
  saveUserConfig(file, {
    ...config,
    models: [{ id: "m2", name: "M2", provider: "mock", baseUrl: "", model: "mock-chat" }],
    defaultModelId: "m2",
  });
  const written = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>;
  assert.equal(written.defaultModelId, "m2");
  assert.equal((written.models as unknown[]).length, 1);
  if (process.platform !== "win32") {
    const { statSync } = await import("node:fs");
    assert.equal(statSync(file).mode & 0o777, 0o600);
  }
});
