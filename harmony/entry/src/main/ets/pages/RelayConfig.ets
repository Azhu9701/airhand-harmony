import { url, util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

export interface RelayConfig {
  server: string;
  fingerprint: string;
}

export interface RelaySelection {
  config: RelayConfig;
  legacyScope: string;
}

export const RELAY_SELECTION_KEY: string = 'relay_selection';

export function normalizeRelayAddress(value: string): string {
  const match = /^(\[[0-9a-f:.]+\]|[a-z0-9.-]+):([0-9]{1,5})$/i.exec(value.trim());
  if (!match || match[1].length > 253) {
    return '';
  }
  const port = Number(match[2]);
  if (port < 1 || port > 65535) {
    return '';
  }
  const host = match[1].toLowerCase();
  if (!host.startsWith('[') && !host.replace(/\.$/, '').split('.').every((label: string) =>
    /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) {
    return '';
  }
  try {
    const hostname = url.URL.parseURL(`http://${host}/`).hostname;
    return hostname ? `${hostname}:${port}` : '';
  } catch {
    return '';
  }
}

export function normalizeRelayFingerprint(value: string): string {
  const fingerprint = value.trim().replace(/^(?:sha-?256\s+)?fingerprint\s*=\s*/i, '')
    .replace(/[:\s]/g, '').toLowerCase();
  return /^[0-9a-f]{64}$/.test(fingerprint) ? fingerprint : '';
}

export function readRelaySelection(raw: string): RelaySelection | undefined {
  try {
    const selection = JSON.parse(raw) as RelaySelection;
    if (typeof selection?.config?.server !== 'string' || typeof selection.config.fingerprint !== 'string') {
      return undefined;
    }
    const server = normalizeRelayAddress(selection.config.server);
    const fingerprint = normalizeRelayFingerprint(selection.config.fingerprint);
    if (server && fingerprint) {
      const legacyScope = /^[a-f0-9]{64}$/.test(selection.legacyScope) ? selection.legacyScope : '';
      return { config: { server: server, fingerprint: fingerprint }, legacyScope: legacyScope };
    }
  } catch {
    // Invalid saved settings need to be entered again.
  }
  return undefined;
}

export function relayScope(config: RelayConfig): string {
  const digest = cryptoFramework.createMd('SHA256');
  digest.updateSync({ data: new util.TextEncoder().encodeInto(`${config.server}\n${config.fingerprint}`) });
  return Array.from(digest.digestSync().data, (byte: number) => byte.toString(16).padStart(2, '0')).join('');
}
