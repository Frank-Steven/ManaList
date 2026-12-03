import { createProviderForModel } from "./ai/factory.js";
import type { AIProvider } from "./ai/provider.js";
import type { Config } from "./config.js";
import {
  configuredVision,
  resolveVisionSupport,
  visionAllowsImages,
  type VisionSupport,
} from "./model-capabilities.js";
import type { ModelConfig } from "./types.js";

export interface ModelProbeResult {
  ok: boolean;
  checkedAt: number;
}

/** GET /v1/models 响应中的单条目（脱敏后：不含 apiKey，以 hasApiKey 代替）。 */
export interface ModelListEntry extends Omit<ModelConfig, "apiKey"> {
  reachable: boolean | null; // null = 尚未探测
  checkedAt: number | null;
  /** 视觉能力三态（B11）：按模型名 + 配置的 vision 解析，供手机端如实显示。 */
  visionStatus: VisionSupport;
  /** 有效结论（= visionStatus 为 supported），兼容只认布尔的旧客户端。 */
  visionEffective: boolean;
  /** 是否已配置密钥（直连 apiKey 或 apiKeyEnv 环境变量存在）。 */
  hasApiKey: boolean;
}

/** 模型生效密钥（v3.1）：直连 apiKey 优先，apiKeyEnv 环境变量兜底。 */
export function apiKeyFor(model: ModelConfig): string | undefined {
  return model.apiKey ?? (model.apiKeyEnv ? process.env[model.apiKeyEnv] : undefined);
}

/** 配置条目 → 对外条目：剥离 apiKey（只写字段，永不进响应）。 */
export function sanitizeModel(m: ModelConfig): Omit<ModelConfig, "apiKey"> & { hasApiKey: boolean } {
  const { apiKey: _drop, ...rest } = m;
  return { ...rest, hasApiKey: apiKeyFor(m) !== undefined && apiKeyFor(m)!.length > 0 };
}

const PROBE_TTL_MS = 30_000;

/**
 * 模型注册中心（design-v3 §6.2）：持有当前生效的模型列表与对应 provider 实例，
 * 提供逐模型连通性探测（带 30s 缓存）与配置重载（POST /v1/models/reload）。
 *
 * v3.1（API 管理器）：增删改/设默认经 upsertModel/removeModel/setDefaultModel，
 * 每次变更回调 onChanged（由宿主持久化到用户配置文件）并重建 provider。
 *
 * 构造时传入 loadConfig 闭包而非路径，便于测试注入内存配置。
 */
export class ModelManager {
  private config: Config;
  private providers = new Map<string, AIProvider>();
  private probeCache = new Map<string, ModelProbeResult>();

  constructor(
    private readonly loadConfigFn: () => Config,
    private readonly probeTimeoutMs = 3000,
    private readonly onChanged?: (cfg: Config) => void,
  ) {
    this.config = loadConfigFn();
    this.rebuildProviders();
  }

  get models(): ModelConfig[] {
    return this.config.models;
  }

  /** defaultModelId 无效时回退到第一个模型（配置容错，不炸服务）。 */
  get defaultModelId(): string {
    const { defaultModelId, models } = this.config;
    return models.some((m) => m.id === defaultModelId) ? defaultModelId : (models[0]?.id ?? "");
  }

  providerFor(id: string): AIProvider | undefined {
    return this.providers.get(id);
  }

  modelFor(id: string): ModelConfig | undefined {
    return this.config.models.find((m) => m.id === id);
  }

  /** 重载配置（重跑 loadConfig 闭包），重建 provider 并清空探测缓存。 */
  reload(): void {
    this.config = this.loadConfigFn();
    this.rebuildProviders();
    this.probeCache.clear();
  }

  private rebuildProviders(): void {
    this.providers.clear();
    for (const m of this.config.models) {
      try {
        this.providers.set(m.id, createProviderForModel(m));
      } catch (err) {
        console.error(`[models] 创建 provider 失败（${m.id}）：${String(err)}`);
      }
    }
  }

  /**
   * 单模型连通性探测（带 TTL 缓存；force 绕过缓存）。
   * mock 恒可达；openai-compat 依次试 {origin}/health、{baseUrl}/models、{origin}/api/tags。
   */
  async probe(id: string, force = false): Promise<ModelProbeResult> {
    if (!force) {
      const cached = this.probeCache.get(id);
      if (cached && Date.now() - cached.checkedAt < PROBE_TTL_MS) return cached;
    }
    const model = this.modelFor(id);
    const ok = model ? await this.doProbe(model) : false;
    const result: ModelProbeResult = { ok, checkedAt: Date.now() };
    this.probeCache.set(id, result);
    return result;
  }

  /** 逐模型探测全部（供 /v1/models 与托盘 5s 看护复用同一缓存）。 */
  async probeAll(): Promise<ModelListEntry[]> {
    const out: ModelListEntry[] = [];
    for (const m of this.config.models) {
      out.push(await this.entryFor(m, await this.probe(m.id)));
    }
    return out;
  }

  /** 单模型对外条目（脱敏 + 能力解析），/v1/models 与 CRUD 响应共用。 */
  async entryFor(m: ModelConfig, p: ModelProbeResult): Promise<ModelListEntry> {
    // B12：与 /v1/chat 门禁共用同一归一（旧 false 无 explicit = 未配置），
    // 否则上报 disabled 会让手机端直接不发图，端到端仍看不到图片。
    const support = resolveVisionSupport(m.model, configuredVision(m));
    return {
      ...sanitizeModel(m),
      reachable: p.ok,
      checkedAt: p.checkedAt,
      visionStatus: support,
      visionEffective: visionAllowsImages(support),
    };
  }

  // ---- v3.1：模型 CRUD（API 管理器） ----

  /** 新增或按 id 更新模型；返回是否新建。变更后重建 provider、清该 id 探测缓存并持久化。 */
  upsertModel(entry: ModelConfig): { created: boolean } {
    const i = this.config.models.findIndex((m) => m.id === entry.id);
    const created = i < 0;
    if (created) {
      this.config.models.push(entry);
    } else {
      this.config.models[i] = entry;
    }
    if (this.config.models.length === 1) this.config.defaultModelId = entry.id;
    this.afterMutation(entry.id);
    return { created };
  }

  /** 删除模型；默认模型被删时回退到剩余第一项。不存在返回 false。 */
  removeModel(id: string): boolean {
    const i = this.config.models.findIndex((m) => m.id === id);
    if (i < 0) return false;
    this.config.models.splice(i, 1);
    if (this.config.defaultModelId === id) {
      this.config.defaultModelId = this.config.models[0]?.id ?? "";
    }
    this.afterMutation(id);
    return true;
  }

  /** 设默认模型；id 不存在返回 false。 */
  setDefaultModel(id: string): boolean {
    if (!this.config.models.some((m) => m.id === id)) return false;
    this.config.defaultModelId = id;
    this.afterMutation(id);
    return true;
  }

  private afterMutation(changedId: string): void {
    this.rebuildProviders();
    this.probeCache.delete(changedId);
    this.onChanged?.(this.config);
  }

  private async doProbe(model: ModelConfig): Promise<boolean> {
    if (model.provider === "mock") return true;
    let origin: string;
    try {
      origin = new URL(model.baseUrl).origin;
    } catch {
      return false;
    }
    // v3.1：探测带密钥——云端端点（DeepSeek 等）的 /models 无 Authorization 必 401，
    // 旧实现会把配好 key 的模型误报「不可达」，托盘与手机端模型列表一起误导。
    const key = apiKeyFor(model);
    const headers: Record<string, string> = {};
    if (key) headers.Authorization = `Bearer ${key}`;
    const candidates = [
      `${model.baseUrl.replace(/\/$/, "")}/models`,
      `${origin}/health`,
      `${origin}/api/tags`,
    ];
    for (const url of candidates) {
      try {
        const res = await fetch(url, {
          headers,
          signal: AbortSignal.timeout(this.probeTimeoutMs),
        });
        if (res.ok) return true;
      } catch {
        // 试下一个
      }
    }
    return false;
  }
}
