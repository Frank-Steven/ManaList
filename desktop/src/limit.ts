/**
 * 极简串行闸（P2-4）：推理端点会调用本地/远程模型，多设备或手动请求
 * 并发会打满模型进程。这里把并发限制在 maxConcurrent，超出排队；队列满时立刻
 * 抛 GateBusyError，由 HTTP 层转成 429 —— 宁可让客户端稍后重试，也不无界排队。
 *
 * v3（design-v3 §6.3）：SerialGate 保持单闸语义；GatePool 按模型 id 分闸——
 * 不同后端（模型配置）可并行，同一后端仍串行。
 */
export class GateBusyError extends Error {
  readonly code = "GATE_BUSY";

  constructor(message = "服务正忙，请稍后重试") {
    super(message);
    this.name = "GateBusyError";
  }
}

export class SerialGate {
  private active = 0;

  private readonly waiting: Array<() => boolean> = [];

  constructor(
    private readonly maxConcurrent = 1,
    private readonly maxQueue = 8,
  ) {}

  get maxConcurrency(): number {
    return this.maxConcurrent;
  }

  get activeCount(): number {
    return this.active;
  }

  get queuedCount(): number {
    return this.waiting.length;
  }

  private acquire(signal?: AbortSignal): Promise<void> {
    if (signal?.aborted) return Promise.reject(signal.reason);
    if (this.active < this.maxConcurrent) {
      this.active++;
      return Promise.resolve();
    }
    if (this.waiting.length >= this.maxQueue) {
      return Promise.reject(new GateBusyError());
    }
    return new Promise<void>((resolve, reject) => {
      const grant = () => {
        signal?.removeEventListener("abort", onAbort);
        // An earlier abort listener may release a slot before onAbort runs.
        if (signal?.aborted) {
          reject(signal.reason);
          return false;
        }
        resolve();
        return true;
      };
      const onAbort = () => {
        const index = this.waiting.indexOf(grant);
        if (index !== -1) this.waiting.splice(index, 1);
        reject(signal?.reason);
      };
      this.waiting.push(grant);
      signal?.addEventListener("abort", onAbort, { once: true });
    });
  }

  private release(): void {
    for (let next = this.waiting.shift(); next; next = this.waiting.shift()) {
      // A granted waiter takes ownership of the slot without changing active.
      if (next()) return;
    }
    this.active--;
  }

  /** 取得一个槽位，返回释放函数；由调用方在响应结束时调用。 */
  async acquireSlot(signal?: AbortSignal): Promise<() => void> {
    // Once granted, the caller owns the slot even if the signal aborts before it resumes.
    await this.acquire(signal);
    let released = false;
    return () => {
      if (released) return;
      released = true;
      this.release();
    };
  }

  /** 包裹一次执行（测试与内部调用用）。 */
  async run<T>(fn: () => Promise<T>): Promise<T> {
    const release = await this.acquireSlot();
    try {
      return await fn();
    } finally {
      release();
    }
  }
}

/**
 * 按 key（模型 id）分闸的闸池（v3）：每个 key 一个独立 SerialGate，
 * 不同 key 并行、同 key 串行；排队上限由各自的 SerialGate 保证。
 *
 * 2026-12：并发上限可按 key 下发（模型配置的 maxConcurrent）——支持并发的
 * 后端（Ollama / llama.cpp -np / 远程 API）不再被串行闸卡住多会话。
 * 配置变更且旧闸空闲时换闸；旧闸还在跑就先用旧上限，等空闲后下一次再换。
 */
export class GatePool {
  private readonly gates = new Map<string, SerialGate>();

  constructor(
    private readonly maxConcurrent = 1,
    private readonly maxQueue = 8,
  ) {}

  gateFor(key: string, maxConcurrent?: number): SerialGate {
    const want =
      maxConcurrent && maxConcurrent >= 1 ? Math.min(8, Math.floor(maxConcurrent)) : this.maxConcurrent;
    let gate = this.gates.get(key);
    if (gate && gate.maxConcurrency !== want && gate.activeCount === 0) {
      // 上限变了且旧闸空闲：直接换闸（在跑的闸保持旧上限直到排空）
      this.gates.delete(key);
      gate = undefined;
    }
    if (!gate) {
      gate = new SerialGate(want, this.maxQueue);
      this.gates.set(key, gate);
    }
    return gate;
  }

  /** 取得指定 key 的一个槽位，返回释放函数；由调用方在响应结束时调用。 */
  acquireSlot(key: string, maxConcurrent?: number, signal?: AbortSignal): Promise<() => void> {
    return this.gateFor(key, maxConcurrent).acquireSlot(signal);
  }
}
