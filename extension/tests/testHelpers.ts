import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { StorageAreaLike } from "../src/vault/storage.ts";

export class MemoryStorageArea implements StorageAreaLike {
  readonly data = new Map<string, unknown>();

  async get<T = Record<string, unknown>>(
    keys?: string | string[] | Record<string, unknown> | null,
  ): Promise<T> {
    if (keys === null || keys === undefined) {
      return Object.fromEntries(this.data.entries()) as T;
    }
    if (typeof keys === "string") {
      const out: Record<string, unknown> = {};
      if (this.data.has(keys)) {
        out[keys] = structuredClone(this.data.get(keys));
      }
      return out as T;
    }
    if (Array.isArray(keys)) {
      const out: Record<string, unknown> = {};
      for (const key of keys) {
        if (this.data.has(key)) {
          out[key] = structuredClone(this.data.get(key));
        }
      }
      return out as T;
    }
    const out: Record<string, unknown> = {};
    for (const [key, fallback] of Object.entries(keys)) {
      out[key] = this.data.has(key)
        ? structuredClone(this.data.get(key))
        : structuredClone(fallback);
    }
    return out as T;
  }

  async set(items: Record<string, unknown>): Promise<void> {
    for (const [key, value] of Object.entries(items)) {
      if (value === undefined) {
        this.data.delete(key);
      } else {
        this.data.set(key, structuredClone(value));
      }
    }
  }

  async remove(keys: string | string[]): Promise<void> {
    const list = Array.isArray(keys) ? keys : [keys];
    for (const key of list) {
      this.data.delete(key);
    }
  }

  async clear(): Promise<void> {
    this.data.clear();
  }
}

export interface AlarmRecord {
  name: string;
  delayInMinutes?: number;
  when?: number;
}

export class MockAlarms {
  readonly created: AlarmRecord[] = [];
  readonly cleared: string[] = [];

  async create(name: string, alarmInfo: { delayInMinutes?: number; when?: number }): Promise<void> {
    this.created.push({ name, ...alarmInfo });
  }

  async clear(name: string): Promise<boolean> {
    this.cleared.push(name);
    return true;
  }
}

export function resolveExtensionRoot(): string {
  const testDir = path.dirname(fileURLToPath(import.meta.url));
  return path.resolve(testDir, "..");
}

export function readBuiltWasmBytes(): Uint8Array {
  const wasmPath = path.join(resolveExtensionRoot(), "wasm", "rc_wasm.wasm");
  return new Uint8Array(fs.readFileSync(wasmPath));
}
