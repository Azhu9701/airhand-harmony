import { useEffect, useState } from "react";
import { fmtCode } from "../lib/devices";
import type { LocalHost, LocalHostAction, LocalHostStatus } from "../lib/api";
import { useT } from "../lib/i18n";
import { store, useStore } from "../lib/store";
import { IconArrowRight, IconCopy, IconShield } from "./Icons";

export function LocalHostPanel({ localHost }: { localHost: LocalHost }) {
  const t = useT();
  const host = useStore((s) => s.localHost);
  const [working, setWorking] = useState<LocalHostAction | null>(null);
  const [message, setMessage] = useState<"copied" | "error" | null>(null);
  const controllers = host?.controllers ?? [];
  const statusDot = controllers.length ? "live" : host?.state === "offline" ? "closed" : host?.state ?? "connecting";

  async function run(action: LocalHostAction) {
    if (working) return;
    setWorking(action);
    setMessage(null);
    try {
      await localHost.action(action);
      if (action === "copyCode") setMessage("copied");
    } catch {
      setMessage("error");
    } finally {
      setWorking(null);
    }
  }

  return (
    <section className="nt-card local-host-card" aria-labelledby="local-host-title">
      <div className="nt-head">
        <div className="hero-icon local-host-icon"><IconShield size={24} /></div>
        <h2 id="local-host-title">{t("localHost.title")}</h2>
        <p className="muted">{t("localHost.hint")}</p>
      </div>
      <div className="local-host-status" role="status">
        <span className={`dot ${statusDot}`} />
        {controllers.length > 0 ? t("localHost.connected", { n: controllers.length }) :
          t(host?.state === "ready" ? "localHost.waiting" : host?.state === "offline" ?
            "localHost.offline" : "localHost.connecting")}
      </div>
      {host?.state === "ready" && host.code && (
        <div className="local-host-codes">
          <div className="local-host-code-row">
            <div>
              <div className="nt-label">{t("localHost.code")}</div>
              <div className="local-host-digits">{fmtCode(host.code)}</div>
            </div>
            <button type="button" className="local-host-action" disabled={working !== null}
              onClick={() => void run("copyCode")}>
              <IconCopy size={15} /> {t("localHost.copyCode")}
            </button>
          </div>
          {host.pairingAvailable && (
            <PairingControls key={`${host.code}:${host.pairingLocked}`} host={host} localHost={localHost}
              working={working !== null} run={run} />
          )}
        </div>
      )}
      {controllers.length > 0 && (
        <div className="local-host-controllers">
          <ul>
            {controllers.map((controller) => (
              <li key={controller.id}>
                <strong>{controller.name || t("localHost.unknownDevice")}</strong>
                {controller.safety && <span>{t("localHost.safety", { code: controller.safety })}</span>}
              </li>
            ))}
          </ul>
          <button type="button" className="local-host-action local-host-disconnect" disabled={working !== null}
            onClick={() => void run("disconnectAll")}>
            {t("localHost.disconnect")}
          </button>
        </div>
      )}
      {message && <p className={message === "error" ? "error-box" : "muted small"} role="status">
        {t(message === "error" ? "localHost.actionFailed" : "menu.copied")}
      </p>}
    </section>
  );
}

function PairingControls({ host, localHost, working, run }: {
  host: LocalHostStatus;
  localHost: LocalHost;
  working: boolean;
  run(action: LocalHostAction): Promise<void>;
}) {
  const t = useT();
  const [show, setShow] = useState(false);
  const [read, setRead] = useState<{ host: LocalHostStatus; code: string | null } | null>(null);
  const current = read?.host === host ? read : null;

  useEffect(() => {
    if (!show || host.pairingLocked) return;
    let active = true;
    void localHost.pairingCode().then(
      (code) => { if (active) setRead({ host, code }); },
      () => { if (active) setRead({ host, code: null }); },
    );
    return () => { active = false; };
  }, [host, localHost, show]);

  const hide = () => {
    setShow(false);
    setRead(null);
  };
  const renew = () => {
    hide();
    void run("renewPairing");
  };

  return (
    <div className="local-host-pairing">
      {host.pairingLocked ? <p className="muted small">{t("localHost.pairingLocked")}</p> : (
        <button type="button" className="local-host-action" aria-expanded={show}
          onClick={() => show ? hide() : setShow(true)}>
          {t(show ? "localHost.hidePairing" : "localHost.showPairing")}
        </button>
      )}
      {show && (
        <div className="local-host-code-row">
          <div className={current?.code ? "local-host-digits" : "muted small"} role="status">
            {current?.code ? fmtCode(current.code) : t(current ? "localHost.pairingUnavailable" : "localHost.loadingPairing")}
          </div>
        </div>
      )}
      {(show || host.pairingLocked) && (
        <button type="button" className="text-btn" disabled={working} onClick={renew}>
          {t("localHost.renewPairing")}
        </button>
      )}
    </div>
  );
}

export function LocalConnectionNotice() {
  const t = useT();
  const count = useStore((s) => s.localHost?.controllers.length ?? 0);
  if (!count) return null;
  return (
    <div className="local-connection-notice">
      <span role="status"><span className="dot live" /> {t("localHost.connected", { n: count })}</span>
      <button type="button" className="text-btn" onClick={store.newTab}>
        {t("localHost.details")} <IconArrowRight size={14} />
      </button>
    </div>
  );
}
