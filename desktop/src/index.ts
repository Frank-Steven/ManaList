import path from "node:path";
import { DESKTOP_ROOT } from "./registry.js";
import { loadOrCreatePairing, PairingManager } from "./auth.js";
import { createServer } from "./server.js";
import { loadConfig, saveUserConfig } from "./config.js";
import { ModelManager } from "./models.js";

const DATA_DIR = path.join(DESKTOP_ROOT, "data");
// v3.1：管理接口的模型变更持久化到 config/local.json（0600，git 忽略）
const USER_CONFIG = path.join(DESKTOP_ROOT, "config", "local.json");

async function main(): Promise<void> {
  const cmd = process.argv[2] ?? "start";

  if (cmd === "pair") {
    const { pairing, created } = loadOrCreatePairing(DATA_DIR);
    console.log(`配对 token${created ? "（新生成）" : ""}: ${pairing.token}`);
    console.log(`手机端请使用请求头: Authorization: Bearer ${pairing.token}`);
    return;
  }

  if (cmd !== "start") {
    console.error(`未知命令: ${cmd}（可用: start | pair）`);
    process.exit(1);
  }

  const cfg = loadConfig();
  const models = new ModelManager(
    () => loadConfig(),
    3000,
    (changed) => saveUserConfig(USER_CONFIG, changed),
  );
  const pairing = new PairingManager(DATA_DIR);
  const server = createServer({
    host: cfg.host,
    port: cfg.port,
    pairing,
    models,
  });
  server.listen(cfg.port, cfg.host, () => {
    console.log(`LinkModel desktop 已启动: http://${cfg.host}:${cfg.port}`);
    console.log(`管理界面: http://${cfg.host}:${cfg.port}/?token=${pairing.token}`);
    console.log(
      `模型：${models.models.map((m) => `${m.id}(${m.provider})`).join(", ")}；默认 ${models.defaultModelId}`,
    );
    if (pairing.created) {
      console.log(`\n首次启动，已生成配对 token: ${pairing.token}`);
      console.log(`手机端请使用请求头: Authorization: Bearer ${pairing.token}\n`);
    } else {
      console.log(`配对 token 已存在（运行 \`npm run pair\` 查看）`);
    }
  });
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
