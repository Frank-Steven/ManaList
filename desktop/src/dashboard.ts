/**
 * 内嵌管理页（v3.1 API 管理器）：GET /?token=<配对码> 单页直出，无构建依赖。
 * 页面从 URL 取配对码作为后续 API 调用的 Bearer token；只监听 loopback，
 * 与 /v1/* 同一信任模型（USB 物理通道 + token 第二道防线）。
 */
export function dashboardHtml(): string {
  return `<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>LinkModel · API 管理</title>
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body { font: 14px/1.6 -apple-system, "PingFang SC", "Segoe UI", sans-serif;
         margin: 0 auto; max-width: 860px; padding: 24px 16px 64px; }
  h1 { font-size: 20px; margin: 0 0 4px; }
  h2 { font-size: 15px; margin: 28px 0 8px; }
  .sub { opacity: .6; margin: 0 0 16px; }
  .card { border: 1px solid rgba(127,127,127,.3); border-radius: 10px; padding: 12px 14px; margin: 10px 0; }
  table { width: 100%; border-collapse: collapse; }
  td, th { text-align: left; padding: 6px 8px; border-bottom: 1px solid rgba(127,127,127,.2); vertical-align: middle; }
  th { font-weight: 600; opacity: .7; font-size: 12px; }
  .dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; margin-right: 6px; }
  .on { background: #34a853; } .off { background: #ea4335; } .unk { background: #999; }
  button { font: inherit; padding: 3px 10px; border-radius: 6px; border: 1px solid rgba(127,127,127,.4);
           background: transparent; color: inherit; cursor: pointer; }
  button:hover { background: rgba(127,127,127,.15); }
  button.primary { background: #1a73e8; border-color: #1a73e8; color: #fff; }
  button.danger { color: #ea4335; }
  input, select { font: inherit; padding: 5px 8px; border-radius: 6px; border: 1px solid rgba(127,127,127,.4);
                  background: transparent; color: inherit; width: 100%; }
  label { display: block; font-size: 12px; opacity: .75; margin: 8px 0 2px; }
  .row { display: grid; grid-template-columns: 1fr 1fr; gap: 0 16px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; word-break: break-all; }
  .muted { opacity: .6; font-size: 12px; }
  #toast { position: fixed; left: 50%; bottom: 24px; transform: translateX(-50%);
           background: #333; color: #fff; padding: 8px 16px; border-radius: 8px; display: none; }
  @media (prefers-color-scheme: dark) { #toast { background: #ddd; color: #222; } }
</style>
</head>
<body>
<h1>LinkModel · API 管理</h1>
<p class="sub" id="status">连接中…</p>

<h2>模型</h2>
<div class="card">
  <table>
    <thead><tr><th></th><th>名称</th><th>端点 / 模型</th><th>密钥</th><th>视觉</th><th>操作</th></tr></thead>
    <tbody id="models"></tbody>
  </table>
</div>

<h2 id="formTitle">添加模型</h2>
<div class="card">
  <input type="hidden" id="f-orig-id">
  <div class="row">
    <div><label>ID（唯一，字母数字与 - _）</label><input id="f-id" placeholder="如 deepseek-v4"></div>
    <div><label>显示名</label><input id="f-name" placeholder="如 DeepSeek V4.1"></div>
  </div>
  <div class="row">
    <div><label>类型</label><select id="f-provider">
      <option value="openai-compat">openai-compat（OpenAI 兼容端点）</option>
      <option value="mock">mock（内置假模型，调试用）</option>
    </select></div>
    <div><label>视觉能力</label><select id="f-vision">
      <option value="">未配置（按模型名推断）</option>
      <option value="true">支持</option>
      <option value="false">关闭</option>
    </select></div>
  </div>
  <div class="row">
    <div><label>并发数（1-8，Ollama / 远程 API 可设 2-4）</label><input id="f-maxConcurrent" type="number" min="1" max="8" placeholder="1（串行）"></div>
    <div></div>
  </div>
  <label>Base URL（OpenAI 兼容根地址）</label><input id="f-baseUrl" placeholder="如 https://api.deepseek.com/v1 或 http://127.0.0.1:8080/v1">
  <div class="row">
    <div><label>模型名</label><input id="f-model" placeholder="如 deepseek-chat"></div>
    <div><label>API Key（只存本机用户配置，不回显）</label><input id="f-apiKey" type="password" placeholder="留空 = 不修改" autocomplete="off"></div>
  </div>
  <div style="margin-top:12px">
    <button class="primary" onclick="saveModel()">保存</button>
    <button onclick="resetForm()">清空</button>
  </div>
</div>

<h2>配对</h2>
<div class="card">
  <div class="mono" id="token"></div>
  <div style="margin-top:8px">
    <button onclick="copyToken()">复制配对码</button>
    <button class="danger" onclick="resetToken()">重置配对码</button>
  </div>
  <p class="muted">手机端经 USB + adb reverse 连接本服务；401 时会自动重新配对。重置后本页会自动换新配对码。</p>
</div>

<div id="toast"></div>
<script>
const params = new URLSearchParams(location.search);
let token = params.get("token") || "";
const $ = (id) => document.getElementById(id);

function toast(msg) {
  const t = $("toast"); t.textContent = msg; t.style.display = "block";
  setTimeout(() => t.style.display = "none", 2200);
}
async function api(path, opts = {}) {
  const res = await fetch(path, {
    ...opts,
    headers: { "Content-Type": "application/json", Authorization: "Bearer " + token, ...(opts.headers || {}) },
  });
  if (!res.ok) {
    let detail = "";
    try { detail = (await res.json()).error || ""; } catch {}
    throw new Error("HTTP " + res.status + (detail ? "：" + detail : ""));
  }
  return res.json();
}

async function refresh() {
  try {
    const h = await fetch("/v1/health").then(r => r.json());
    const data = await api("/v1/models");
    $("status").textContent =
      "服务正常 · 默认模型 " + (data.defaultModelId || "（无）") + " · 共 " + data.models.length + " 个模型";
    renderModels(data);
  } catch (e) {
    $("status").textContent = "连接失败：" + e.message + "（配对码可能已重置，请从托盘菜单重新打开本页）";
  }
}

function visionLabel(e) {
  return e.visionStatus === "supported" ? "支持" : e.visionStatus === "disabled" ? "已关闭" : "未确认";
}

function renderModels(data) {
  const tb = $("models");
  tb.innerHTML = "";
  for (const m of data.models) {
    const tr = document.createElement("tr");
    const dot = m.reachable === null ? "unk" : m.reachable ? "on" : "off";
    const isDef = m.id === data.defaultModelId;
    tr.innerHTML =
      '<td><span class="dot ' + dot + '"></span></td>' +
      "<td><b>" + esc(m.name) + "</b>" + (isDef ? ' <span class="muted">默认</span>' : "") +
      '<br><span class="muted">' + esc(m.id) + " · " + esc(m.provider) + "</span></td>" +
      '<td class="mono">' + esc(m.baseUrl || "—") + "<br>" + esc(m.model) + "</td>" +
      "<td>" + (m.hasApiKey ? "已配置" : '<span class="muted">无</span>') + "</td>" +
      "<td>" + visionLabel(m) + "</td>" +
      "<td></td>";
    const ops = tr.lastChild;
    ops.append(
      btn("探测", () => probe(m.id)),
      isDef ? document.createTextNode("") : btn("设默认", () => setDefault(m.id)),
      btn("编辑", () => fillForm(m)),
      btn("删除", () => removeModel(m.id), "danger"),
    );
    tb.appendChild(tr);
  }
  if (data.models.length === 0) {
    tb.innerHTML = '<tr><td colspan="6" class="muted">暂无模型，用下方表单添加</td></tr>';
  }
}

function esc(s) {
  return String(s ?? "").replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
}
function btn(label, fn, cls) {
  const b = document.createElement("button");
  b.textContent = label; if (cls) b.className = cls;
  b.style.marginRight = "6px"; b.onclick = () => fn().catch(e => toast(e.message));
  return b;
}

async function probe(id) {
  const e = await api("/v1/models/" + encodeURIComponent(id) + "/probe", { method: "POST" });
  toast(e.reachable ? "可达 ✓" : "不可达 ✗");
  refresh();
}
async function setDefault(id) { await api("/v1/models/default", { method: "POST", body: JSON.stringify({ id }) }); toast("已设为默认"); refresh(); }
async function removeModel(id) {
  if (!confirm("删除模型 " + id + "？")) return;
  await api("/v1/models/" + encodeURIComponent(id), { method: "DELETE" });
  toast("已删除"); resetForm(); refresh();
}

function fillForm(m) {
  $("formTitle").textContent = "编辑模型：" + m.id;
  $("f-orig-id").value = m.id;
  $("f-id").value = m.id; $("f-id").disabled = true;
  $("f-name").value = m.name; $("f-provider").value = m.provider;
  $("f-baseUrl").value = m.baseUrl || ""; $("f-model").value = m.model;
  $("f-vision").value = m.vision === true ? "true" : m.vision === false ? "false" : "";
  $("f-maxConcurrent").value = m.maxConcurrent || "";
  $("f-apiKey").value = "";
  scrollTo(0, 0);
}
function resetForm() {
  $("formTitle").textContent = "添加模型";
  $("f-orig-id").value = ""; $("f-id").disabled = false;
  for (const k of ["f-id", "f-name", "f-baseUrl", "f-model", "f-apiKey", "f-maxConcurrent"]) $(k).value = "";
  $("f-provider").value = "openai-compat"; $("f-vision").value = "";
}

async function saveModel() {
  const origId = $("f-orig-id").value;
  const body = {
    id: $("f-id").value.trim(),
    name: $("f-name").value.trim(),
    provider: $("f-provider").value,
    baseUrl: $("f-baseUrl").value.trim(),
    model: $("f-model").value.trim(),
  };
  const v = $("f-vision").value;
  const mc = parseInt($("f-maxConcurrent").value, 10);
  if (mc >= 1) body.maxConcurrent = Math.min(8, mc);
  if (v !== "") { body.vision = v === "true"; body.visionExplicit = true; }
  const key = $("f-apiKey").value;
  if (key) body.apiKey = key;
  if (origId) {
    delete body.id;
    await api("/v1/models/" + encodeURIComponent(origId), { method: "PUT", body: JSON.stringify(body) });
    toast("已保存");
  } else {
    await api("/v1/models", { method: "POST", body: JSON.stringify(body) });
    toast("已添加");
  }
  resetForm(); refresh();
}

function copyToken() { navigator.clipboard.writeText(token).then(() => toast("配对码已复制")); }
async function resetToken() {
  if (!confirm("重置配对码？手机端会在下次 401 时自动重配。")) return;
  const r = await api("/v1/pair", { method: "POST", body: '{"reset":true}' });
  token = r.token;
  history.replaceState(null, "", "?token=" + encodeURIComponent(token));
  showToken(); toast("配对码已重置");
}
function showToken() { $("token").textContent = token; }

showToken();
if (!token) $("status").textContent = "缺少配对码：请从托盘菜单「打开管理界面」进入本页。";
else refresh();
</script>
</body>
</html>`;
}
