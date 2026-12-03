import { useCallback, useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { api } from "./api";
import type { MsgKey } from "./i18n";
import type { RemoteSession } from "./session";

type Point = { x: number; y: number };
type Press = {
  id: number;
  canvas: HTMLCanvasElement;
  point: Point;
  clientX: number;
  clientY: number;
  at: number;
  moved: boolean;
};

function imagePoint(canvas: HTMLCanvasElement, event: PointerEvent): Point | null {
  const rect = canvas.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return null;
  const x = (event.clientX - rect.left) / rect.width;
  const y = (event.clientY - rect.top) / rect.height;
  return x >= 0 && x <= 1 && y >= 0 && y <= 1 ? { x, y } : null;
}

function moved(press: Press, event: PointerEvent): boolean {
  return Math.hypot(event.clientX - press.clientX, event.clientY - press.clientY) >= 7;
}

type DebugTransport = "usb" | "wireless";
type DebugStatus = { transport: DebugTransport | null; error: string | null };

/// 把后端的机器错误码变成给用户看的提示（phoneControl.* 键，见 locales）
export function phoneErrorKey(code: string | null): MsgKey {
  switch (code) {
    case "noTarget": return "phoneControl.noTarget";
    case "multipleTargets": return "phoneControl.multipleTargets";
    case "hdcUnavailable": return "phoneControl.hdcUnavailable";
    case "invalidEndpoint": return "phoneControl.invalidEndpoint";
    case "unsupported": return "phoneControl.unsupported";
    default: return "phoneControl.connectFailed";
  }
}

export function useHarmonyDebug(session: RemoteSession, onError: () => void) {
  const sid = api.kind === "desktop" && session.state === "live" && /^harmony/i.test(session.hostOs)
    && session.stats.width > 0 && session.stats.height > 0 ? session.sid : null;
  const [debugSession, setDebugSession] = useState<{ sid: number; transport: DebugTransport } | null>(null);
  const [enabledSid, setEnabledSid] = useState<number | null>(null);
  const [connectError, setConnectError] = useState<string | null>(null);
  const [connecting, setConnecting] = useState(false);
  const transport = debugSession?.sid === sid ? debugSession.transport : null;
  const enabled = transport !== null && sid === enabledSid;

  useEffect(() => {
    setDebugSession(null);
    setEnabledSid(null);
    setConnectError(null);
    if (sid === null) return;
    let current = true;
    void invoke<DebugStatus>("harmony_debug_transport").then((status) => {
      if (!current) return;
      if (status.transport === "usb" || status.transport === "wireless") {
        setDebugSession({ sid, transport: status.transport });
      } else {
        setConnectError(status.error ?? "unknown");
      }
    }).catch(() => {});
    return () => { current = false; };
  }, [session, sid]);

  /// 连上无线调试的地址（IP:端口）；返回是否连上了
  const connect = useCallback(async (endpoint: string): Promise<boolean> => {
    if (sid === null) return false;
    setConnecting(true);
    try {
      const status = await invoke<DebugStatus>("harmony_debug_connect", { endpoint: endpoint || null });
      if (status.transport === "usb" || status.transport === "wireless") {
        setDebugSession({ sid, transport: status.transport });
        setConnectError(null);
        return true;
      }
      setConnectError(status.error ?? "unknown");
      return false;
    } catch {
      return false;
    } finally {
      setConnecting(false);
    }
  }, [sid]);

  useEffect(() => {
    if (!enabled || sid === null) return;
    const screen = session.screen;
    let press: Press | null = null;
    let running = false;
    let mounted = true;
    const isLive = () => session.state === "live" && session.sid === sid && document.hasFocus();
    const clear = () => { press = null; };
    const down = (event: PointerEvent) => {
      if (running || press || !event.isTrusted || !event.isPrimary || event.button !== 0 || !isLive()) return;
      const canvas = event.target;
      if (!(canvas instanceof HTMLCanvasElement) || !canvas.classList.contains("remote-canvas")) return;
      const point = imagePoint(canvas, event);
      if (!point) return;
      screen.setPointerCapture(event.pointerId);
      press = { id: event.pointerId, canvas, point, clientX: event.clientX, clientY: event.clientY, at: event.timeStamp, moved: false };
      event.preventDefault();
    };
    const move = (event: PointerEvent) => {
      if (press?.id === event.pointerId) press.moved ||= moved(press, event);
    };
    const up = (event: PointerEvent) => {
      if (press?.id !== event.pointerId) return;
      const start = press;
      clear();
      if (!event.isTrusted || !isLive() || !screen.contains(start.canvas)) return;
      const point = imagePoint(start.canvas, event);
      const display = session.displays[0];
      const swipe = moved(start, event);
      if (!point || !display || (start.moved && !swipe)) return;
      const durationMs = Math.round(Math.max(0, event.timeStamp - start.at));
      running = true;
      void invoke("harmony_debug_gesture", {
        width: display.width,
        height: display.height,
        gesture: { from: start.point, to: swipe ? point : null, durationMs },
      }).catch(() => { if (mounted && isLive()) onError(); }).finally(() => { running = false; });
    };
    screen.addEventListener("pointerdown", down);
    screen.addEventListener("pointermove", move);
    screen.addEventListener("pointerup", up);
    screen.addEventListener("pointercancel", clear);
    screen.addEventListener("lostpointercapture", clear);
    window.addEventListener("blur", clear);
    return () => {
      mounted = false;
      if (press && screen.hasPointerCapture(press.id)) screen.releasePointerCapture(press.id);
      clear();
      screen.removeEventListener("pointerdown", down);
      screen.removeEventListener("pointermove", move);
      screen.removeEventListener("pointerup", up);
      screen.removeEventListener("pointercancel", clear);
      screen.removeEventListener("lostpointercapture", clear);
      window.removeEventListener("blur", clear);
    };
  }, [enabled, onError, session, sid]);

  return {
    transport,
    enabled,
    toggle: () => setEnabledSid(enabled ? null : sid),
    connect,
    connectError,
    connecting,
  };
}
