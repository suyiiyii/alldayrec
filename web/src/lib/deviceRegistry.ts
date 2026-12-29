import { ApiError, get, post } from "./api";
import { t } from "../i18n";

export interface RegisteredDevice {
  id: string;
  raw_device: string | null;
  alias: string;
  archived: boolean;
  first_bind: number | null;
}

export interface DeviceRegistry {
  devices: RegisteredDevice[];
  import_sources: Record<string, string | null>;
}

export async function loadRegistry() {
  if (import.meta.env.MODE === "demo") return null;
  try {
    const result = await get<DeviceRegistry>("/api/devices");
    if (!Array.isArray(result?.devices) || !result.import_sources || typeof result.import_sources !== "object")
      throw new Error(t("err.server"));
    return result;
  } catch (e) {
    if (e instanceof ApiError && e.status === 404) return null; // server from before the registry
    throw e;
  }
}

export const editDevice = (id: string, alias: string, archived: boolean) =>
  post<RegisteredDevice>(`/api/devices/${encodeURIComponent(id)}`, { alias, archived }, "PATCH");

export const reserveBatch = (batch: string, requestId: string, source: string, name: string) =>
  post<{ batch: string; source_device_id: string | null }>("/api/import-batches", {
    batch,
    request_id: requestId,
    ...(source === "new" ? { new_device_name: name.trim() } : source ? { source_device_id: source } : {}),
  });
