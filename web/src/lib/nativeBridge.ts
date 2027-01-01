import { call as apiCall } from "./api.ts";

// Request/response channel for installed apps. Keep old AllDayRec messages independent.
type Method = "scan_qr" | "share" | "notify" | "recorder_status" | "device_command"
  | "recording_control" | "set_recording_source" | "upload_status" | "retry_upload"
  | "open_permissions" | "open_device" | "open_connection" | "device_action";
type Reply = { ok: true; result: Record<string, unknown> } | { ok: false; error: { code: string; message: string } };
interface BridgeHost {
  AllDayRecBridge?: { postMessage(data: string): void };
  __alldayrecGesture?: (raw: string) => void;
  __alldayrecBridgeClaim?: (id: string, data: string) => boolean;
  __alldayrecBridgeReply?: (id: string, reply: Reply) => void;
}

export function installBridge(host: BridgeHost) {
  const pending = new Map<string, { raw: string; finish: (reply: Reply) => void }>();
  // A subframe can post to the channel, but cannot put its message in this
  // top-level document's map. Match the entire request, not just a caller id.
  host.__alldayrecBridgeClaim = (id, data) => {
    const item = pending.get(id);
    if (!data || !item || item.raw !== data) return false;
    item.raw = "";
    return true;
  };
  host.__alldayrecBridgeReply = (id, reply) => pending.get(id)?.finish(reply);

  const request = (method: string, params: object): Promise<Reply> =>
    new Promise((resolve) => {
      const channel = host.AllDayRecBridge;
      if (typeof channel?.postMessage !== "function") {
        return resolve({ ok: false, error: { code: "unsupported_method", message: "Bridge unavailable" } });
      }
      const id = crypto.getRandomValues(new Uint32Array(4)).join("-");
      const raw = JSON.stringify({ id, method, params });
      const finish = (reply: Reply) => {
        clearTimeout(timer);
        pending.delete(id);
        resolve(reply);
      };
      const timer = setTimeout(() => finish({ ok: false, error: { code: "timeout", message: "No reply" } }),
        method === "capabilities" ? 3000 : 120000);
      pending.set(id, { raw, finish });
      try {
        if (method === "recording_control" && (params as { source?: unknown }).source === "bean") {
          host.__alldayrecGesture?.(raw);
        }
        channel.postMessage(raw);
      } catch {
        finish({ ok: false, error: { code: "io_error", message: "Bridge unavailable" } });
      }
    });

  let discovery: Promise<readonly string[]> | undefined;
  let details: Record<string, unknown> | undefined;
  function capabilities(refresh = false) {
    if (refresh) discovery = details = undefined;
    return (discovery ??= request("capabilities", {}).then((r) => {
      if (r.ok && Array.isArray(r.result.methods)) {
        const methods = r.result.methods.filter((v) => typeof v === "string");
        const { raw_op_ranges: ranges } = r.result;
        const allowed = !methods.includes("device_command") ? []
          : ranges === undefined ? [[64, 95]]
          : Array.isArray(ranges) ? ranges.filter((pair) =>
              Array.isArray(pair) && pair.length === 2 && pair.every(Number.isInteger) &&
              pair[0] >= 48 && pair[0] <= pair[1] && pair[1] <= 127) : [];
        details = { recording_actions: [], device_actions: [], ...r.result, methods, raw_op_ranges: allowed };
        return methods;
      }
      discovery = undefined;
      return [];
    }));
  }
  async function call(method: Method, params: object = {}): Promise<Reply> {
    // No await inside a bean click handler. Discovery must precede the tap.
    if (method === "recording_control" && (params as { source?: unknown }).source === "bean") {
      if (Array.isArray(details?.methods) && details.methods.includes(method)) return request(method, params);
      return { ok: false, error: { code: "unsupported_method", message: "Discover capabilities before tapping" } };
    }
    if (!(await capabilities()).includes(method)) {
      return { ok: false, error: { code: "unsupported_method", message: "Unavailable on this app" } };
    }
    return request(method, params);
  }
  // Server pages choose when to request a configured command. Merely opening
  // a tab or refreshing client configuration must not run all offered commands.
  async function command(id: string): Promise<Reply> {
    if (!(await capabilities()).includes("device_command")) {
      return { ok: false, error: { code: "unsupported_method", message: "Recorder commands unavailable" } };
    }
    try {
      const config = await apiCall<{device_commands?: unknown}>("/api/client-config", {
        mode: "same-origin", redirect: "error", cache: "no-store",
      });
      const offers = config.device_commands;
      const offer = Array.isArray(offers) && offers.find((item) => item?.command_id === id);
      if (offer) return call("device_command", offer);
      return { ok: false, error: { code: "invalid_params", message: "Unknown command" } };
    } catch {
      return { ok: false, error: { code: "io_error", message: "Command unavailable" } };
    }
  }
  return { capabilities, call, command, get details() { return details; } };
}

export const nativeBridge =
  typeof window !== "undefined" && window.top === window.self && typeof (window as BridgeHost).AllDayRecBridge?.postMessage === "function"
    ? installBridge(window as BridgeHost)
    : undefined;
