import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { RelayConfig, relayScope } from '../pages/RelayConfig';

export interface HostRegistration {
  code: number;
  secret: string;
}

export interface HostPeer {
  key: string;
  name: string;
  since: number;
}

export interface HostPairing {
  code: string;
  locked: boolean;
  paired: HostPeer[];
}

export interface HostCredentials {
  identity?: string;
  reclaim?: HostRegistration;
  pairing?: HostPairing;
  /// 这一次"往这台中继共享"的本机标识（新版被控端每个 `relays` 项都要带 `token`，
  /// 通知和操作都靠它指认是哪一台；不是凭据，但要稳定，重启后沿用同一个）
  token?: string;
}

const MAX_RECORD_BYTES: number = 64 * 1024;

export function validHostIdentity(identity: string | undefined): boolean {
  return typeof identity === 'string' && /^[0-9a-f]{64}$/i.test(identity);
}

export function validHostRegistration(reclaim: HostRegistration | undefined): boolean {
  return reclaim !== undefined && reclaim !== null && Number.isInteger(reclaim.code) &&
    reclaim.code >= 0 && reclaim.code <= 999999 && typeof reclaim.secret === 'string' &&
    /^[0-9a-f]{32}$/i.test(reclaim.secret);
}

export function readHostPairing(code: string | undefined, locked: boolean | undefined,
  paired: HostPeer[] | undefined): HostPairing | undefined {
  if (typeof code !== 'string' || !/^[0-9]{6}$/.test(code) || typeof locked !== 'boolean' || !Array.isArray(paired)) {
    return undefined;
  }
  const peers = paired.filter((peer: HostPeer): boolean => peer !== null &&
    typeof peer.key === 'string' && /^[0-9a-f]{64}$/i.test(peer.key) &&
    typeof peer.name === 'string' && Number.isSafeInteger(peer.since)).slice(-64);
  return { code: code, locked: locked, paired: peers };
}

// Keep registration and the authorized controller list together in the app sandbox.
export class HostCredentialStore {
  private readonly path: string;
  private lastRecord: string = '';

  constructor(directory: string, relay: RelayConfig) {
    this.path = directory ? `${directory}/airhand-share-${relayScope(relay)}.json` : '';
  }

  load(): HostCredentials {
    const result: HostCredentials = {};
    if (!this.path) {
      return result;
    }
    try {
      if (!fileIo.accessSync(this.path) || fileIo.statSync(this.path).size > MAX_RECORD_BYTES) {
        return result;
      }
      const raw = fileIo.readTextSync(this.path);
      const saved = JSON.parse(raw) as HostCredentials;
      if (!saved) {
        return result;
      }
      if (validHostIdentity(saved.identity)) {
        result.identity = saved.identity;
      }
      if (validHostRegistration(saved.reclaim)) {
        result.reclaim = saved.reclaim;
      }
      if (typeof saved.token === 'string' && /^[0-9a-zA-Z-]{8,64}$/.test(saved.token)) {
        result.token = saved.token;
      }
      result.pairing = readHostPairing(saved.pairing?.code, saved.pairing?.locked, saved.pairing?.paired);
      this.lastRecord = raw;
    } catch {
      // An unavailable or damaged record must not prevent a new share.
    }
    return result;
  }

  save(credentials: HostCredentials): boolean {
    if (!this.path) {
      return false;
    }
    const record = JSON.stringify(credentials);
    if (record === this.lastRecord) {
      return true;
    }
    const temporary = `${this.path}.tmp`;
    try {
      const bytes = new util.TextEncoder().encodeInto(record);
      if (bytes.byteLength > MAX_RECORD_BYTES) {
        return false;
      }
      const file = fileIo.openSync(temporary, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        if (fileIo.writeSync(file.fd, record) !== bytes.byteLength) {
          throw new Error('incomplete credential write');
        }
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      fileIo.renameSync(temporary, this.path);
      this.lastRecord = record;
      return true;
    } catch {
      try {
        fileIo.unlinkSync(temporary);
      } catch {
        // The previous record is still available if the replacement failed.
      }
      return false;
    }
  }
}
