import { bundleManager } from '@kit.AbilityKit';
import { deviceInfo, screenLock } from '@kit.BasicServicesKit';
import { display } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import airhand from 'libairhand.so';
import { RelayConfig } from '../pages/RelayConfig';
import { HostCredentials, HostCredentialStore, HostPairing, HostPeer, HostRegistration,
  readHostPairing, validHostIdentity, validHostRegistration } from './HostCredentials';

const CREDENTIAL_SAVE_ERROR: string = '共享凭据暂时无法保存，下次可能需要重新配对。';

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

/// 一个"共享入口"：往这台中继共享时用的全部本机状态（新版被控端的每个 `relays` 项）。
interface HostRelayActivation {
  server: string;
  token: string;
  lanPort: null;
  fingerprint: string;
  trust: null;
  identity: string | null;
  reclaim: HostRegistration | null;
  pairing: HostPairing | null;
}

interface HostConfig {
  relays: HostRelayActivation[];
  name: string;
  os: string;
  version: string;
  displays: HostDisplay[];
  codecs: string[];
  input: boolean;
  viewOnly: boolean;
  touch: boolean;
  actions: string[];
  confirmScreenShare: boolean;
}

interface CaptureEvent {
  type: string;
}

type SharePhase = 'connecting' | 'ready' | 'authorizing' | 'sharing' | 'offline';

export interface ConnectedController {
  id: string;
  name: string;
  safety: string;
}

interface HostEvent {
  type: string;
  code?: number;
  secret?: string;
  key?: string;
  server?: string;
  token?: string;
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
  request?: ConnectedController;
  viewer?: ConnectedController;
  message: string;
}

export function idleHostShareStatus(): HostShareStatus {
  return { phase: 'offline', code: '', pairingCode: '', pairingLocked: false, message: '' };
}

export class HostShare {
  private status: HostShareStatus = idleHostShareStatus();
  private controllers: ConnectedController[] = [];
  private dismissed: Set<string> = new Set<string>();
  private viewerId: string = '';
  private host: number = 0;
  private capture: number = 0;
  /// 正在共享的这台中继和它的本机标识：新版被控端的操作都要指明是哪一台
  private server: string = '';
  private token: string = '';
  private timer: number = -1;
  private deadline: number = 0;
  private foreground: boolean = true;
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

  setForeground(foreground: boolean): void {
    this.foreground = foreground;
    if (!foreground && !this.capture) {
      this.stop();
    }
  }

  listen(relay: RelayConfig): void {
    if (this.host || !this.foreground || deviceInfo.sdkApiVersion < 24) {
      return;
    }
    this.status = idleHostShareStatus();
    try {
      const bundle = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.credentialStore = new HostCredentialStore(this.filesDir, relay);
      this.credentials = this.credentialStore.load();
      let token = this.credentials.token;
      if (!token) {
        token = util.generateRandomUUID(true).replace(/-/g, '');
        this.credentials.token = token;
        // 存不下也能共用这一次，下次会换一个标识重新登记
        this.credentialStore.save(this.credentials);
      }
      this.server = relay.server;
      this.token = token;
      const config: HostConfig = {
        relays: [{
          server: relay.server, token: this.token, lanPort: null, fingerprint: relay.fingerprint, trust: null,
          identity: this.credentials.identity ?? null, reclaim: this.credentials.reclaim ?? null,
          pairing: this.credentials.pairing ?? null
        }],
        name: 'Airhand 鸿蒙手机', os: 'HarmonyOS', version: bundle.versionName,
        displays: this.displays(this.getScreen()), codecs: ['h264'],
        // 鸿蒙手机只被看，不给控制端注入输入
        input: false, viewOnly: true, touch: false, actions: [], confirmScreenShare: true
      };
      this.host = airhand.hostStart(JSON.stringify(config));
      if (this.host <= 0) {
        throw new Error('could not register host');
      }
      this.status.phase = 'connecting';
      this.timer = setInterval(() => this.poll(), 60);
      this.publish();
    } catch {
      this.stop('无法获取本机控制码，请重试。');
    }
  }

  accept(id: string): void {
    if (!this.foreground || this.status.phase !== 'ready' || this.status.request?.id !== id) {
      return;
    }
    this.viewerId = id;
    this.status.message = '';
    try {
      this.screen = this.getScreen();
      this.capture = airhand.hostCaptureStart(this.screen.width, this.screen.height);
      if (this.capture <= 0) {
        throw new Error('capture unavailable');
      }
      this.status.phase = 'authorizing';
      this.deadline = Date.now() + 45000;
      this.publish();
    } catch {
      this.endShare('无法启动屏幕共享，请检查是否有应用正在录屏。');
    }
  }

  decline(id: string): void {
    if (this.status.phase !== 'ready' || this.status.request?.id !== id) {
      return;
    }
    this.dismiss(id);
    this.publish();
  }

  endShare(message: string = ''): void {
    const id = this.viewerId;
    this.viewerId = '';
    this.stopCapture();
    if (id) {
      this.dismiss(id);
    }
    if (!this.foreground) {
      this.stop(message);
      return;
    }
    this.status.phase = this.status.code ? 'ready' : 'connecting';
    this.status.message = message;
    this.publish();
  }

  stop(message: string = ''): void {
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    this.stopCapture();
    const host = this.host;
    this.host = 0;
    this.viewerId = '';
    this.controllers = [];
    this.dismissed.clear();
    if (host > 0) {
      this.pollHostCredentials(host);
      airhand.hostStop(host);
    }
    this.credentialStore = undefined;
    this.credentials = {};
    this.server = '';
    this.token = '';
    this.status = idleHostShareStatus();
    this.status.message = message;
    this.publish();
  }

  refreshPairingCode(): void {
    if (!this.host || this.status.phase !== 'ready') {
      return;
    }
    try {
      airhand.hostCall(this.host, JSON.stringify({
        op: 'newPairingCode', server: this.server, token: this.token
      }));
    } catch {
      this.status.message = '配对码更新失败，请重试。';
      this.publish();
    }
  }

  private stopCapture(): void {
    const capture = this.capture;
    this.capture = 0;
    this.screen = undefined;
    this.checkingLock = false;
    this.lastLockCheck = 0;
    if (capture > 0) {
      airhand.hostCaptureStop(capture);
    }
  }

  private dismiss(id: string): void {
    this.dismissed.add(id);
    try {
      this.decide(id, false);
    } catch {
      // The viewer may have already disconnected.
    }
  }

  private decide(id: string, allow: boolean): void {
    airhand.hostCall(this.host, JSON.stringify({
      op: 'screenShareDecision', server: this.server, token: this.token, sessionId: id, allow: allow
    }));
  }

  private getScreen(): ScreenGeometry {
    const screen = display.getDefaultDisplaySync();
    if (screen.width <= 0 || screen.height <= 0) {
      throw new Error('missing display dimensions');
    }
    return { id: screen.id, width: screen.width, height: screen.height, rotation: screen.rotation };
  }

  private displays(screen: ScreenGeometry): HostDisplay[] {
    return [{ index: 0, name: '手机屏幕', x: 0, y: 0, width: screen.width, height: screen.height, primary: true }];
  }

  private sameScreen(old: ScreenGeometry): boolean {
    const current = this.getScreen();
    return current.id === old.id && current.width === old.width && current.height === old.height &&
      current.rotation === old.rotation;
  }

  private poll(): void {
    try {
      for (let i = 0; i < 24 && this.host; i++) {
        const raw = airhand.hostPoll(this.host);
        if (!raw) {
          break;
        }
        this.handleEvent(JSON.parse(raw) as HostEvent);
      }
      if (this.capture) {
        this.pollCapture();
      }
    } catch {
      this.stop('连接或共享已中断，请重试。');
    }
  }

  private pollCapture(): void {
    const screen = this.screen;
    if (!screen || !this.sameScreen(screen)) {
      this.endShare('屏幕方向或尺寸已变化，共享已停止。');
      return;
    }
    this.checkScreenLock();
    for (let i = 0; i < 8; i++) {
      const raw = airhand.hostCapturePoll(this.capture);
      if (!raw) {
        break;
      }
      const event = JSON.parse(raw) as CaptureEvent;
      if (event.type === 'stopped' || event.type === 'paused' || event.type === 'error') {
        this.endShare('系统已结束或暂停屏幕共享。');
        return;
      }
      if (event.type === 'started' && this.status.phase === 'authorizing') {
        this.completeAuthorization(screen);
        if (!this.capture) {
          return;
        }
      }
    }
    if (this.status.phase === 'authorizing' && Date.now() > this.deadline) {
      this.endShare('未在系统窗口确认，共享请求已结束。');
    }
  }

  private completeAuthorization(screen: ScreenGeometry): void {
    airhand.hostCall(this.host, JSON.stringify({ op: 'displays', displays: this.displays(screen) }));
    try {
      this.decide(this.viewerId, true);
    } catch {
      this.endShare('对方已取消连接。');
      return;
    }
    try {
      airhand.hostCaptureBind(this.capture, this.host);
    } catch {
      this.endShare('无法发送共享画面，请对方重新连接。');
      return;
    }
    this.status.phase = 'sharing';
    this.publish();
  }

  private handleEvent(event: HostEvent): void {
    this.saveHostCredentials(event);
    if (event.type === 'registered' && event.code !== undefined && Number.isInteger(event.code) &&
      event.code >= 0 && event.code <= 999999) {
      this.status.code = String(event.code).padStart(6, '0');
      if (!this.capture) {
        if (this.status.phase === 'connecting' && this.status.message !== CREDENTIAL_SAVE_ERROR) {
          this.status.message = '';
        }
        this.status.phase = 'ready';
      }
    } else if (event.type === 'pairing' && event.state) {
      this.status.pairingCode = event.state.code ?? '';
      this.status.pairingLocked = event.state.locked === true;
    } else if (event.type === 'controllers') {
      this.controllers = event.list ?? [];
      for (const id of this.dismissed) {
        if (!this.controllers.some((controller: ConnectedController) => controller.id === id)) {
          this.dismissed.delete(id);
        }
      }
      if (this.viewerId && !this.controllers.some((controller: ConnectedController) => controller.id === this.viewerId)) {
        this.endShare('对方已断开连接。');
        return;
      }
    } else if (event.type === 'released' || (event.type === 'server' && event.state?.state === 'disconnected')) {
      this.controllers = [];
      this.status.code = '';
      this.endShare('中继已断开，正在重新连接。');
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
        this.endShare('手机已锁屏，共享已停止。');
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
    const request = this.status.phase === 'ready' ?
      this.controllers.find((controller: ConnectedController) => !this.dismissed.has(controller.id)) : undefined;
    const viewer = this.controllers.find((controller: ConnectedController) => controller.id === this.viewerId);
    this.status.request = request;
    this.status.viewer = viewer;
    this.onStatus({ phase: this.status.phase, code: this.status.code, pairingCode: this.status.pairingCode,
      pairingLocked: this.status.pairingLocked, request: request, viewer: viewer, message: this.status.message });
  }
}
