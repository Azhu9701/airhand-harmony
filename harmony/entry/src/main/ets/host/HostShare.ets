import { bundleManager } from '@kit.AbilityKit';
import { deviceInfo, screenLock } from '@kit.BasicServicesKit';
import { display } from '@kit.ArkUI';
import airhand from 'libairhand.so';
import { RelayConfig } from '../pages/RelayConfig';
import { HostCredentials, HostCredentialStore, HostPairing, HostPeer, HostRegistration,
  readHostPairing, validHostIdentity, validHostRegistration } from './HostCredentials';

const CREDENTIAL_SAVE_ERROR: string = '共享凭据暂时无法保存，下次可能需要重新配对。';

type SharePhase = 'idle' | 'authorizing' | 'connecting' | 'sharing';

interface ScreenGeometry {
  id: number;
  width: number;
  height: number;
  rotation: number;
}

interface HostDisplay {
  index: number;
  name: string;
  x: number;
  y: number;
  width: number;
  height: number;
  primary: boolean;
}

interface HostConfig {
  server: string;
  fingerprint: string;
  name: string;
  os: string;
  version: string;
  displays: HostDisplay[];
  codecs: string[];
  input: boolean;
  identity?: string;
  reclaim?: HostRegistration;
  pairing?: HostPairing;
}

interface CaptureEvent {
  type: string;
}

interface ConnectedController {
  name: string;
  safety: string;
}

interface HostEvent {
  type: string;
  code?: number;
  secret?: string;
  key?: string;
  state?: HostEventState;
  list?: ConnectedController[];
}

interface HostEventState {
  state?: string;
  code?: string;
  locked?: boolean;
  paired?: HostPeer[];
}

export interface HostShareStatus {
  phase: SharePhase;
  code: string;
  pairingCode: string;
  pairingLocked: boolean;
  controllers: ConnectedController[];
  message: string;
}

export function idleHostShareStatus(): HostShareStatus {
  return { phase: 'idle', code: '', pairingCode: '', pairingLocked: false, controllers: [], message: '' };
}

export class HostShare {
  private status: HostShareStatus = idleHostShareStatus();
  private host: number = 0;
  private capture: number = 0;
  private timer: number = -1;
  private deadline: number = 0;
  private screen: ScreenGeometry | undefined = undefined;
  private lastLockCheck: number = 0;
  private checkingLock: boolean = false;
  private readonly onStatus: (status: HostShareStatus) => void;
  private readonly filesDir: string;
  private credentialStore?: HostCredentialStore;
  private credentials: HostCredentials = {};

  constructor(onStatus: (status: HostShareStatus) => void, filesDir: string) {
    this.onStatus = onStatus;
    this.filesDir = filesDir;
  }

  start(relay: RelayConfig): void {
    if (this.status.phase !== 'idle') {
      return;
    }
    if (deviceInfo.sdkApiVersion < 24) {
      this.status.message = '当前系统版本不支持此屏幕共享功能。';
      this.publish();
      return;
    }
    this.status = idleHostShareStatus();
    try {
      this.screen = this.getScreen();
      this.capture = airhand.hostCaptureStart(this.screen.width, this.screen.height);
      if (this.capture <= 0) {
        throw new Error('capture unavailable');
      }
    } catch {
      this.stop('无法启动系统屏幕共享。请检查是否有其他应用正在录屏。');
      return;
    }
    this.status.phase = 'authorizing';
    this.deadline = Date.now() + 45000;
    this.timer = setInterval(() => this.poll(relay), 40);
    this.publish();
  }

  stop(message: string = ''): void {
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    const capture = this.capture;
    const host = this.host;
    this.capture = 0;
    this.host = 0;
    this.screen = undefined;
    this.checkingLock = false;
    this.lastLockCheck = 0;
    try {
      if (capture > 0) {
        airhand.hostCaptureStop(capture);
      }
    } finally {
      if (host > 0) {
        try {
          this.pollHostCredentials(host);
        } finally {
          airhand.hostStop(host);
        }
      }
      this.credentialStore = undefined;
      this.credentials = {};
      this.status = idleHostShareStatus();
      this.status.message = message;
      this.publish();
    }
  }

  refreshPairingCode(): void {
    if (this.host === 0) {
      return;
    }
    try {
      airhand.hostCall(this.host, JSON.stringify({ op: 'newPairingCode' }));
    } catch {
      this.status.message = '配对码更新失败，请重试。';
      this.publish();
    }
  }

  private getScreen(): ScreenGeometry {
    const screen = display.getDefaultDisplaySync();
    if (screen.width <= 0 || screen.height <= 0) {
      throw new Error('missing display dimensions');
    }
    return { id: screen.id, width: screen.width, height: screen.height, rotation: screen.rotation };
  }

  private sameScreen(): boolean {
    const old = this.screen;
    if (!old) {
      return false;
    }
    const current = this.getScreen();
    return current.id === old.id && current.width === old.width && current.height === old.height &&
      current.rotation === old.rotation;
  }

  private poll(relay: RelayConfig): void {
    try {
      if (!this.sameScreen()) {
        this.stop('屏幕方向或尺寸已变化，请重新开始共享。');
        return;
      }
      for (let i = 0; i < 8 && this.capture; i++) {
        const raw = airhand.hostCapturePoll(this.capture);
        if (!raw) {
          break;
        }
        const event = JSON.parse(raw) as CaptureEvent;
        if (event.type === 'started' && !this.host) {
          this.register(relay);
        } else if (event.type === 'stopped' || event.type === 'paused' || event.type === 'error') {
          this.stop('系统已结束或暂停屏幕采集。');
          return;
        }
      }
      if (this.status.phase !== 'sharing' && Date.now() > this.deadline) {
        this.stop(this.host ? '连接中继超时，请检查网络及中继设置。' : '等待系统确认超时，请重新开始共享。');
        return;
      }
      this.checkScreenLock();
      for (let i = 0; i < 24 && this.host; i++) {
        const raw = airhand.hostPoll(this.host);
        if (!raw) {
          break;
        }
        this.handleEvent(JSON.parse(raw) as HostEvent);
      }
    } catch {
      this.stop('共享中断，请重新开始。');
    }
  }

  private register(relay: RelayConfig): void {
    const screen = this.screen;
    if (!screen) {
      throw new Error('no screen');
    }
    const screenInfo: HostDisplay = { index: 0, name: '手机屏幕', x: 0, y: 0,
      width: screen.width, height: screen.height, primary: true };
    const bundle = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    this.credentialStore = new HostCredentialStore(this.filesDir, relay);
    this.credentials = this.credentialStore.load();
    const config: HostConfig = { server: relay.server, fingerprint: relay.fingerprint, name: 'Airhand 鸿蒙手机',
      os: 'HarmonyOS', version: bundle.versionName, displays: [screenInfo], codecs: ['h264'], input: false,
      identity: this.credentials.identity, reclaim: this.credentials.reclaim, pairing: this.credentials.pairing };
    this.host = airhand.hostStart(JSON.stringify(config));
    if (this.host <= 0) {
      throw new Error('could not register host');
    }
    airhand.hostCaptureBind(this.capture, this.host);
    this.status.phase = 'connecting';
    this.deadline = Date.now() + 15000;
    this.publish();
  }

  private handleEvent(event: HostEvent): void {
    this.saveHostCredentials(event);
    if (event.type === 'registered' && event.code !== undefined && Number.isInteger(event.code) &&
      event.code >= 0 && event.code <= 999999) {
      this.status.code = String(event.code).padStart(6, '0');
      this.status.phase = 'sharing';
    } else if (event.type === 'pairing' && event.state) {
      this.status.pairingCode = event.state.code ?? '';
      this.status.pairingLocked = event.state.locked === true;
    } else if (event.type === 'controllers') {
      this.status.controllers = event.list ?? [];
    } else if (event.type === 'released' || (event.type === 'server' && event.state?.state === 'disconnected')) {
      this.stop('已与中继断开，请重新开始共享。');
      return;
    } else if (event.type !== 'identity') {
      return;
    }
    this.publish();
  }

  private saveHostCredentials(event: HostEvent): void {
    if (event.type === 'identity' && validHostIdentity(event.key)) {
      this.credentials.identity = event.key;
    } else if (event.type === 'registered' && event.code !== undefined && event.secret !== undefined) {
      const reclaim: HostRegistration = { code: event.code, secret: event.secret };
      if (!validHostRegistration(reclaim)) {
        return;
      }
      this.credentials.reclaim = reclaim;
    } else if (event.type === 'pairing') {
      const pairing = readHostPairing(event.state?.code, event.state?.locked, event.state?.paired);
      if (!pairing) {
        return;
      }
      this.credentials.pairing = pairing;
    } else {
      return;
    }

    if (!this.credentialStore?.save(this.credentials)) {
      this.status.message = CREDENTIAL_SAVE_ERROR;
    } else if (this.status.message === CREDENTIAL_SAVE_ERROR) {
      this.status.message = '';
    }
  }

  private pollHostCredentials(host: number): void {
    try {
      for (let i = 0; i < 24; i++) {
        const raw = airhand.hostPoll(host);
        if (!raw) {
          return;
        }
        this.saveHostCredentials(JSON.parse(raw) as HostEvent);
      }
    } catch {
      // Stopping the capture and host takes priority over saving pending updates.
    }
  }

  private checkScreenLock(): void {
    const capture = this.capture;
    if (this.checkingLock || Date.now() - this.lastLockCheck < 500) {
      return;
    }
    this.lastLockCheck = Date.now();
    this.checkingLock = true;
    screenLock.isScreenLocked().then((locked: boolean): void => {
      if (this.capture === capture && locked) {
        this.stop('手机已锁屏，共享已停止。');
      }
    }).catch((): void => {
      // Native capture still observes the system privacy and capture states.
    }).finally((): void => {
      if (this.capture === capture) {
        this.checkingLock = false;
      }
    });
  }

  private publish(): void {
    this.onStatus({ phase: this.status.phase, code: this.status.code, pairingCode: this.status.pairingCode,
      pairingLocked: this.status.pairingLocked, controllers: this.status.controllers, message: this.status.message });
  }
}
