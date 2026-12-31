import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { KeyCode } from '@kit.InputKit';
import { display as displayManager, KeyboardAvoidMode as IMEAvoidMode, LengthMetrics, window } from '@kit.ArkUI';
import airhand from 'libairhand.so';
import { FoldCrease, setAirhandSessionLive } from '../entryability/EntryAbility';
import { HostShare, HostShareStatus, idleHostShareStatus } from '../host/HostShare';
import { HostSharePanel } from '../host/HostSharePage';
import { ActionIcon } from './ActionIcons';
import { RemoteIme } from './RemoteIme';
import { TouchFeedback } from './TouchFeedback';
import { VoiceDictation } from './VoiceDictation';
import { clamp, clampOffset, desktopFrame, DesktopFrame, miniMapPosition, reframeOffset, revealTypingPoint, visibleDesktop,
  ViewportOffset, zoomOffset } from './DesktopViewport';

import { normalizeRelayAddress, normalizeRelayFingerprint, readRelaySelection, RelayConfig, RelaySelection,
  RELAY_SELECTION_KEY, relayScope } from './RelayConfig';

const RELAY_CHECK_TIMEOUT_MS: number = 12000;
const BG: string = '#141918';
const PANEL: string = '#1C2421';
const FIELD: string = '#242E29';
const CANVAS: string = '#0D1210';
const BORDER: string = '#35443E';
const INK: string = '#F1F7F3';
const MUTED: string = '#ACBEB5';
const ACCENT: string = '#88EDBD';
const ACCENT_INK: string = '#0C261A';
const ACTIVE_CONTROL: string = '#294339';
const WAITING: string = '#F3CF92';
const ERROR: string = '#FFAD97';
const MAX_CLIPBOARD_BYTES: number = 1024 * 1024;
const MAX_TOUCH_POINTS: number = 10;
const MAP_WIDTH: number = 104;
const MAP_HEIGHT: number = 60;
const CODE_SLOTS: number[] = [0, 1, 2, 3, 4, 5];
type SessionSheet = '' | 'display' | 'quality' | 'more' | 'clipboard' | 'status' | 'disconnect' | 'switch';

interface IconOptions {
  icon: ActionIcon;
  tint: ResourceColor;
  size?: number;
}

interface IconLabelOptions {
  icon: ActionIcon;
  label: string;
  tint: ResourceColor;
  fontSize?: number;
}

interface SheetButtonOptions {
  label: string;
  icon: ActionIcon;
  value?: string;
  action: () => void;
  enabled?: boolean;
  selected?: boolean;
  danger?: boolean;
  opensSheet?: boolean;
}

interface ToolButtonOptions {
  label: string;
  icon: ActionIcon;
  selected: boolean;
  enabled?: boolean;
  action: () => void;
}

/// 一路画面看哪个显示器、属于哪个分配代次（被控端换源时递增，旧代次的帧要丢掉）。
interface DisplayStream {
  display: number;
  generation: number;
}

/// 连不上的时候界面该怎么办（`airhand-link` 的 `policy::Retry`）：`stop` 停手，
/// `whenOnline` 等这台被控端上线，`after` 过 `delayMs` 再试并把 `failures` 带回去。
interface Retry {
  action: string;
  delayMs?: number;
  failures?: number;
}

interface Problem {
  kind: string;
  recovery?: Retry;
}

interface RelayState {
  state: string;
  reason?: Problem;
}

interface ServiceEvent {
  type: string;
  state?: RelayState;
  key?: string;
  code?: number;
  generation?: number;
  online?: number[];
  offline?: number[];
}

interface PendingRelay {
  handle: number;
  selection: RelaySelection;
  scope: string;
  deadline: number;
  identity: string;
}

interface HostRecord {
  code: string;
  hostName: string;
  hostKey: string;
  resume: number[] | null;
  directTouch?: boolean;
}

interface SavedDevice {
  code: string;
  name: string;
  directTouch: boolean;
}

/// `watchDevices` 的一项：控制码 + 上次连接拿到的重连凭证（没有凭证就问不出状态）
interface WatchedDevice {
  code: number;
  resume: number[];
}

/// 握手必须明确说这是哪种会话（`SessionMode`，见 `airhand-proto` 的 handshake）
interface SessionMode {
  kind: string;
}

const DESKTOP_MODE: SessionMode = { kind: 'desktop' };

/// 一路画面看哪个显示器、短边上限多少（`StreamView`；0 = 不限）
interface StreamView {
  display: number;
  maxShort: number;
}

interface SessionInfo extends HostRecord {
  sid: number;
  safety: string;
}

interface QualitySettings {
  fps: number;
  bitrateKbps: number;
  maxShort: number;
  adaptive: boolean;
  codec: string;
  drawCursor: boolean;
  /// 本机参与的 RIV 视频层（`1 << video_id`）：0 表示只要无损桌面
  rivVideoMask: number;
}

interface VideoPreset {
  id: string;
  title: string;
  settings: QualitySettings;
}

interface ResolutionChoice {
  id: string;
  title: string;
}

const RESOLUTION_CHOICES: ResolutionChoice[] = [
  { id: 'auto', title: '适应屏幕' },
  { id: 'native', title: '原画' }
];

const VIDEO_PRESETS: VideoPreset[] = [
  { id: 'low', title: '省流', settings: { fps: 30, bitrateKbps: 1500, maxShort: 720, adaptive: true, codec: 'riv', drawCursor: true, rivVideoMask: 0 } },
  { id: 'balanced', title: '均衡', settings: { fps: 30, bitrateKbps: 4000, maxShort: 1080, adaptive: true, codec: 'riv', drawCursor: true, rivVideoMask: 0 } },
  { id: 'smooth', title: '流畅', settings: { fps: 60, bitrateKbps: 6500, maxShort: 1080, adaptive: true, codec: 'riv', drawCursor: true, rivVideoMask: 0 } },
  { id: 'sharp', title: '清晰', settings: { fps: 30, bitrateKbps: 8500, maxShort: 1440, adaptive: true, codec: 'riv', drawCursor: true, rivVideoMask: 0 } }
];

interface RemoteDisplay {
  index: number;
  name: string;
  width: number;
  height: number;
  primary: boolean;
}

interface ConnectReply {
  ok?: SessionInfo;
  err?: Problem;
}

interface HostNotice {
  kind: string;
  detail?: string;
  screen?: boolean;
  input?: boolean;
}

interface SessionEvent {
  type: string;
  hostname?: string;
  touch?: boolean;
  text?: string;
  displays?: RemoteDisplay[];
  shown?: DisplayStream[];
  maxStreams?: number;
  stream?: number;
  width?: number;
  height?: number;
  frames?: number;
  fps?: number;
  rttMs?: number | null;
  direct?: boolean;
  notice?: HostNotice;
  reason?: Problem;
  recovery?: Retry;
}

type ContactPhase = 'down' | 'move' | 'up' | 'cancel';

interface RemoteContact {
  id: number;
  x: number;
  y: number;
}

interface InputEvent {
  type: string;
  id?: number;
  phase?: ContactPhase;
  x?: number;
  y?: number;
  dx?: number;
  dy?: number;
  button?: string;
  down?: boolean;
  code?: string;
  text?: string;
}

function problemText(problem?: Problem): string {
  switch (problem?.kind) {
    case 'serverUnreachable': return '中继暂时无法连接';
    case 'serverLost': return '中继连接已中断';
    case 'serverTimeout': return '中继响应超时';
    case 'notConnected': return '正在连接中继，请稍后再试';
    case 'certMismatch': return '中继证书指纹不匹配';
    case 'incompatible': return '客户端与中继版本不兼容';
    case 'peerIncompatible': return '两端 Airhand 版本不兼容';
    case 'invalidCode': return '请输入六位控制码';
    case 'codeNotFound': return '找不到此控制码，请在被控电脑上确认';
    case 'rateLimited': return '尝试次数过多，请稍后再试';
    case 'hostBusy': return '电脑的连接数已满';
    case 'hostOffline': return '电脑暂时离线';
    case 'hostKeyChanged': return '电脑的身份已变更。确认控制码来自信任的电脑后，可在下方更换身份。';
    case 'pairingRequired': return '请输入被控电脑上显示的配对码';
    case 'pairingFailed': return '配对码不正确，请核对后重试';
    case 'pairingUnavailable': return '请在被控电脑上生成新的配对码';
    case 'hostEnded': return '被控电脑已结束会话';
    case 'hostUnresponsive': return '被控电脑未响应';
    case 'kicked': return '重连凭证已失效，请重新连接';
    case 'codeChanged': return '控制码已变更，请输入新码';
    case 'sessionEnded': return '远程会话已结束';
    default: return '连接失败，请重试';
  }
}

@Entry
@Component
struct Index {
  @State private code: string = '';
  @State private pairing: string = '';
  @State private pairingFor: string = '';
  @State private relay: string = 'disconnected';
  @State private relayProblem: string = '';
  @State private relayConfig: RelayConfig | undefined = undefined;
  @State private relaySettingsOpen: boolean = false;
  @State private shareStatus: HostShareStatus = idleHostShareStatus();
  private hostShare?: HostShare;
  @State private relayAddress: string = '';
  @State private relayFingerprint: string = '';
  @State private relaySettingsProblem: string = '';
  @State private checkingRelay: boolean = false;
  @State private canImportLegacyDevices: boolean = false;
  @State private importLegacyDevices: boolean = false;
  @State @Watch('onPhaseChanged') private phase: string = 'idle';
  @State private problem: string = '';
  @State private storageProblem: string = '';
  @State private devices: SavedDevice[] = [];
  /// 已保存设备的在线状态（`devicePresence` 快照）：两个列表里都没有的是"不知道"
  @State private onlineCodes: string[] = [];
  @State private offlineCodes: string[] = [];
  @State private manageDevices: boolean = false;
  @State private forgetCode: string = '';
  @State private changedHostCode: string = '';
  @State private confirmIdentity: boolean = false;
  @State private hostName: string = '';
  @State private safety: string = '';
  @State private stats: string = '';
  @State private sessionSheet: SessionSheet = '';
  @State private switchCode: string = '';
  @State private viewOnly: boolean = false;
  @State private leftHanded: boolean = false;
  @State private contentWidth: number = 0;
  @State private contentHeight: number = 0;
  private contentTop: number = 0;
  @State private devicesOpen: boolean = false;
  @State private codePageOpen: boolean = false;
  @State private codeEditing: boolean = false;
  @State private codeCaret: number = 0;
  @State private rememberDevice: boolean = true;
  @State private clipboardPending: boolean = false;
  @State private clipboardText: string = '';
  @State private clipboardStatus: string = '';
  @State private displays: RemoteDisplay[] = [];
  @State private currentDisplay: number = -1;
  /// 第 0 路画面现在绑定的是哪个显示器的哪个代次（见 `DisplayStream`）。
  @State private currentGeneration: number = 0;
  @State private pendingDisplay: number = -1;
  @State private videoPreset: string = 'balanced';
  /// 外层编码：默认 RIV（无损桌面，文字清晰）；这台设备画不出 RIV 时退回 H.264
  @State private videoCodec: string = 'riv';
  /// 传输分辨率：`auto` 按画面在手机上的物理像素要，`native` 不受限（原画）
  @State private resolutionMode: string = 'auto';
  @State private pictureProblem: string = '';
  @State private qualityPending: boolean = false;
  @State private captureNotice: string = '';
  @State private inputNotice: string = '';
  @State private soundEnabled: boolean = false;
  @State private soundNotice: string = '';
  @State private keyboardOpen: boolean = false;
  @State private typingTarget: ViewportOffset | undefined = undefined;
  @State private typingPictureWidth: number = 0;
  @State private typingNotice: string = '';
  @State private voiceRecording: boolean = false;
  @State private zoom: number = 1;
  @State private panX: number = 0;
  @State private panY: number = 0;
  @State private canvasWidth: number = 0;
  @State private canvasHeight: number = 0;
  @State private canvasLeft: number = 0;
  @State private canvasTop: number = 0;
  @State private videoWidth: number = 0;
  @State private videoHeight: number = 0;
  @State private hasFrames: boolean = false;
  @State private surfaceReady: boolean = false;
  @State private direct: boolean = false;
  @State private hostTouch: boolean = false;
  @StorageProp('airhandWide') private wide: boolean = false;
  @StorageProp('airhandFoldCreases') private foldCreases: FoldCrease[] = [];
  @StorageProp('airhandWindowHeight') private windowHeight: number = 0;
  @StorageProp('airhandKeyboardInset') private keyboardInset: number = 0;

  private store?: preferences.Preferences;
  private knownHosts: Map<string, HostRecord> = new Map<string, HostRecord>();
  private currentRelayScope: string = '';
  private legacyRelayScope: string = '';
  private pendingRelay?: PendingRelay;
  private controller: XComponentController = new XComponentController();
  private remoteIme: RemoteIme = new RemoteIme();
  private dictation: VoiceDictation = new VoiceDictation();
  private voiceAttempt: number = 0;
  private voiceHeld: boolean = false;
  private codeController: TextInputController = new TextInputController();
  private pairingController: TextInputController = new TextInputController();
  private codeFocusPending: boolean = false;
  private handle: number = 0;
  private sid: number = 0;
  private surfaceId: string = '';
  @State private activeCode: string = '';
  private activeHost?: HostRecord;
  private retainActiveHost: boolean = true;
  private pollTimer: number = -1;
  private retryTimer: number = -1;
  private displayTimer: number = -1;
  private connectGeneration: number = 0;
  private retryCount: number = 0;
  /// 连续失败的次数，按 `Retry::After` 的要求带回下一次 `connect`。
  private retryFailures: number = 0;
  /// 媒体线程当前按哪个代次解画面；`-1` 表示还没接上。
  private attachedGeneration: number = -1;
  /// 在线状态订阅的编号：只认最近发出的那一次的回执
  private presenceGeneration: number = 0;
  private watchedGeneration: number = 0;
  /// 画面大小/旋转/缩放稳定之后再要一次分辨率
  private fitTimer: number = -1;
  /// 最近一次要过的短边上限（`-1` 表示还没要过）
  private requestedFit: number = -1;
  private visible: boolean = true;
  private soundUpdate: Promise<void> = Promise.resolve();
  private orientationChanged: boolean = false;
  private orientationUpdate: Promise<void> = Promise.resolve();

  private feedback: TouchFeedback = new TouchFeedback();
  private remoteContacts: Map<number, RemoteContact> = new Map<number, RemoteContact>();
  private directPinchScale: number = 0;
  private directPanActive: boolean = false;
  private lastMotionAt: number = 0;
  private pointerSpeed: number = 0;
  private gestureStarted: number = 0;
  private maxFingers: number = 0;
  private previousCount: number = 0;
  private primaryId: number = -1;
  private gestureMoved: boolean = false;
  private reduceFingers: boolean = false;
  private buttonHeld: boolean = false;
  private lastX: number = 0;
  private lastY: number = 0;
  private firstX: number = 0;
  private firstY: number = 0;
  private scrollX: number = 0;
  private scrollY: number = 0;
  private carryX: number = 0;
  private carryY: number = 0;
  private dragTimer: number = -1;
  private fingerSpan: number = 0;
  private twoFingerAction: string = '';

  aboutToAppear(): void {
    this.getUIContext().setKeyboardAvoidMode(IMEAvoidMode.RESIZE);
    try {
      const context = this.getUIContext().getHostContext();
      if (context) {
        if (deviceInfo.sdkApiVersion >= 24) {
          this.hostShare = new HostShare((status: HostShareStatus): void => { this.shareStatus = status; }, context.filesDir);
        }
        this.store = preferences.getPreferencesSync(context, { name: 'airhand_controller' });
        const selection = readRelaySelection(this.readSetting(RELAY_SELECTION_KEY));
        if (selection) {
          this.activateRelay(selection, relayScope(selection.config));
        }
        this.canImportLegacyDevices = !this.legacyRelayScope &&
          Object.keys(this.store.getAllSync()).some((key: string) => /^host_[0-9]{6}$/.test(key));
        this.leftHanded = this.readSetting('toolbar_side') === 'left';
        const savedPreset = this.readSetting('video_preset');
        if (VIDEO_PRESETS.some((preset: VideoPreset) => preset.id === savedPreset)) {
          this.videoPreset = savedPreset;
        }
        const savedCodec = this.readSetting('video_codec');
        if (savedCodec === 'h264' || savedCodec === 'riv') {
          this.videoCodec = savedCodec;
        }
        const savedResolution = this.readSetting('resolution_mode');
        if (savedResolution === 'auto' || savedResolution === 'native') {
          this.resolutionMode = savedResolution;
        }
      } else {
        this.storageProblem = '设备记录暂时无法保存';
      }
    } catch {
      this.storageProblem = '设备记录暂时无法读取';
    }
    if (this.relayConfig) {
      this.start();
    } else {
      this.openRelaySettings();
    }
  }

  onPageShow(): void {
    this.visible = true;
    this.hostShare?.setForeground(true);
    this.listenForShareRequests();
    this.syncAudio();
    if (this.handle !== 0 || this.pendingRelay) {
      this.startPolling();
    }
    if (this.phase === 'reconnecting' || this.phase === 'waiting') {
      this.scheduleReconnect(0);
    }
  }

  onPageHide(): void {
    this.visible = false;
    this.hostShare?.setForeground(false);
    this.syncAudio();
    this.closeKeyboard();
    this.cancelDictation();
    this.cancelGesture(true);
    this.stopPolling();
    this.clearRetry();
  }

  onBackPress(): boolean {
    if (this.relaySettingsOpen) {
      if (this.relayConfig || this.checkingRelay) {
        this.closeRelaySettings();
        return true;
      }
      return false;
    }
    if (this.sessionSheet) {
      this.dismissSessionSheet();
      return true;
    }
    if (this.keyboardOpen) {
      this.closeKeyboard();
      return true;
    }
    if (this.phase === 'live' && !this.devicesOpen) {
      this.browseDevices();
      return true;
    }
    if (this.phase !== 'idle' && this.phase !== 'live') {
      this.closeSession();
      return true;
    }
    if (this.codePageOpen) {
      this.closeCodePage();
      return true;
    }
    if (this.devicesOpen) {
      this.returnToSession();
      return true;
    }
    return false;
  }

  aboutToDisappear(): void {
    this.hostShare?.stop();
    this.hostShare = undefined;
    this.closeSession();
    this.stopPolling();
    this.stopRelayCheck();
    this.stopController();
  }

  private readSetting(key: string): string {
    try {
      const value = this.store?.getSync(key, '');
      return typeof value === 'string' ? value : '';
    } catch {
      this.storageProblem = '设备记录暂时无法读取';
      return '';
    }
  }

  private relayKey(key: string, scope: string = this.currentRelayScope,
    legacyScope: string = this.legacyRelayScope): string {
    return scope === legacyScope ? key : `${scope}_${key}`;
  }

  private readHost(code: string): HostRecord | undefined {
    const cached = this.knownHosts.get(code);
    if (cached) {
      return cached;
    }
    try {
      const raw = this.readSetting(this.relayKey(`host_${code}`));
      const record = raw ? JSON.parse(raw) as HostRecord : undefined;
      if (record?.code === code && /^[a-f0-9]{64}$/i.test(record.hostKey)) {
        this.knownHosts.set(code, record);
        return record;
      }
    } catch {
      this.storageProblem = '设备记录暂时无法读取';
    }
    return undefined;
  }

  private async flushSettings(): Promise<void> {
    try {
      await this.store?.flush();
    } catch {
      this.storageProblem = '设备记录暂时无法保存';
    }
  }

  private loadDevices(): void {
    const last = this.readSetting(this.relayKey('last_code'));
    const raw = this.readSetting(this.relayKey('recent_devices'));
    let codes: string[] = [];
    try {
      if (raw) {
        const saved = JSON.parse(raw) as string[];
        if (Array.isArray(saved)) {
          codes = saved.filter((code: string) => typeof code === 'string' && /^[0-9]{6}$/.test(code));
        }
      } else if (this.store) {
        const prefix = this.relayKey('host_');
        codes = Object.keys(this.store.getAllSync()).filter((key: string) => key.startsWith(prefix))
          .map((key: string) => key.slice(prefix.length));
      }
    } catch {
      this.storageProblem = '设备列表暂时无法读取';
    }
    const devices: SavedDevice[] = [];
    const seen = new Set<string>();
    for (const code of [last, ...codes]) {
      if (!/^[0-9]{6}$/.test(code) || seen.has(code)) {
        continue;
      }
      seen.add(code);
      const record = this.readHost(code);
      if (record) {
        devices.push({ code: code, name: record.hostName || code, directTouch: record.directTouch === true });
      }
    }
    this.devices = devices;
  }

  private persistDevices(): void {
    const codes = this.devices.map((device: SavedDevice) => device.code);
    this.store?.putSync(this.relayKey('recent_devices'), JSON.stringify(codes));
    if (codes.length > 0) {
      this.store?.putSync(this.relayKey('last_code'), codes[0]);
    } else {
      this.store?.deleteSync(this.relayKey('last_code'));
    }
    this.flushSettings();
    this.syncPresence();
  }

  /// 订阅已保存设备的在线状态（`watchDevices` → `devicePresence` 快照）。
  /// 只有存着重连凭证的设备问得出来；其余的照旧显示"已配对"，不猜。
  private syncPresence(): void {
    if (this.handle === 0) {
      return;
    }
    const devices: WatchedDevice[] = [];
    for (const device of this.devices) {
      const resume = this.readHost(device.code)?.resume;
      if (resume && Array.isArray(resume) && resume.length === 16) {
        devices.push({ code: Number(device.code), resume: resume });
      }
    }
    if (devices.length === 0) {
      this.watchedGeneration = 0;
      this.onlineCodes = [];
      this.offlineCodes = [];
      return;
    }
    const generation = ++this.presenceGeneration;
    this.watchedGeneration = generation;
    airhand.call(this.handle, JSON.stringify({
      cmd: 'watchDevices', generation: generation, devices: devices
    })).catch(() => {
      // 订阅失败不影响连接；下次连上中继会再问一遍
    });
  }

  private presence(code: string): string {
    if (this.onlineCodes.includes(code)) {
      return '在线';
    }
    if (this.offlineCodes.includes(code)) {
      return '离线';
    }
    return '已配对';
  }

  private hasDeviceColumns(): boolean {
    return this.contentWidth >= 600;
  }

  private availableHeight(): number {
    if (this.windowHeight > 0 && this.keyboardInset > 0) {
      return Math.min(this.contentHeight || this.windowHeight,
        this.windowHeight - this.keyboardInset - Math.max(0, this.contentTop));
    }
    return this.contentHeight || this.windowHeight;
  }

  private useSideToolbar(): boolean {
    return this.wide && this.contentWidth >= 800 && this.availableHeight() >= (this.keyboardOpen ? 512 : 400);
  }

  private updateContentSize(area: Area): void {
    const width = Number(area.width);
    const height = Number(area.height);
    if (width <= 0 || height <= 0) {
      return;
    }
    if (this.hasDeviceColumns() && width < 600 &&
      (this.phase !== 'live' || this.devicesOpen) && (this.codeEditing || this.code.length > 0)) {
      this.codeFocusPending = this.codeEditing;
      this.codePageOpen = true;
    }
    this.contentTop = Number(area.globalPosition.y);
    this.contentWidth = width;
    this.contentHeight = height;
  }

  private browseDevices(): void {
    this.closeKeyboard();
    this.cancelDictation();
    this.dismissSessionSheet();
    this.cancelGesture(true);
    this.devicesOpen = true;
  }

  private returnToSession(): void {
    this.closeCodePage();
    this.devicesOpen = false;
    this.manageDevices = false;
    this.forgetCode = '';
  }

  private stopCodeEditing(): void {
    this.codeFocusPending = false;
    if (this.codeEditing) {
      this.codeController.stopEditing();
      this.codeEditing = false;
    }
    if (this.pairingFor) {
      this.pairingController.stopEditing();
    }
  }

  private closeCodePage(): void {
    this.stopCodeEditing();
    this.codePageOpen = false;
  }

  private focusCode(): void {
    if (this.codeFocusPending) {
      this.codeFocusPending = false;
      try {
        this.getUIContext().getFocusController().requestFocus('airhand_code');
      } catch {
        // The control remains available for touch focus.
      }
    }
  }

  private canConnectByCode(): boolean {
    return this.relay === 'connected' && (this.phase === 'idle' || this.phase === 'live') &&
      this.code.length === 6 && this.changedHostCode !== this.code &&
      (this.phase === 'live' || this.pairingFor !== this.code || this.pairing.length === 6);
  }

  private requestConnection(code: string): void {
    if (this.phase === 'live') {
      if (code === this.activeCode) {
        this.returnToSession();
      } else {
        this.stopCodeEditing();
        this.showSessionSheet('switch');
        this.switchCode = code;
      }
      return;
    }
    this.stopCodeEditing();
    this.connect();
  }

  private confirmDeviceSwitch(): void {
    const code = this.switchCode;
    if (this.phase !== 'live' || !code) {
      return;
    }
    this.closeSession();
    this.onCodeChanged(code);
    this.codePageOpen = !this.hasDeviceColumns();
    this.connect();
  }

  private chooseDevice(device: SavedDevice): void {
    if (this.phase === 'live') {
      if (this.relay === 'connected' || device.code === this.activeCode) {
        this.requestConnection(device.code);
      }
      return;
    }
    if (this.phase !== 'idle' || this.relay !== 'connected') {
      return;
    }
    this.onCodeChanged(device.code);
    if (this.changedHostCode === device.code) {
      this.problem = problemText({ kind: 'hostKeyChanged' });
      this.codePageOpen = !this.hasDeviceColumns();
      return;
    }
    if (this.pairingFor !== device.code || this.pairing.length === 6) {
      this.requestConnection(device.code);
    }
  }

  private forgetDevice(code: string): void {
    if (this.forgetCode !== code) {
      this.forgetCode = code;
      return;
    }
    try {
      this.store?.deleteSync(this.relayKey(`host_${code}`));
      this.knownHosts.delete(code);
      this.devices = this.devices.filter((device: SavedDevice) => device.code !== code);
      this.persistDevices();
      if (this.code === code) {
        this.onCodeChanged('');
      }
      if (this.changedHostCode === code) {
        this.changedHostCode = '';
      }
    } catch {
      this.storageProblem = '无法移除设备记录';
    }
    this.forgetCode = '';
  }

  private saveHost(info: SessionInfo): void {
    const record: HostRecord = {
      code: info.code.replace(/[^0-9]/g, ''), hostName: info.hostName, hostKey: info.hostKey, resume: info.resume,
      directTouch: this.direct
    };
    this.activeHost = record;
    if (!this.retainActiveHost) {
      return;
    }
    this.knownHosts.set(record.code, record);
    try {
      this.store?.putSync(this.relayKey(`host_${record.code}`), JSON.stringify(record));
      const device: SavedDevice = { code: record.code, name: record.hostName || record.code, directTouch: this.direct };
      this.devices = [device, ...this.devices.filter((entry: SavedDevice) => entry.code !== record.code)];
      this.persistDevices();
    } catch {
      this.storageProblem = '设备记录暂时无法保存';
    }
  }

  private activateRelay(selection: RelaySelection, scope: string): void {
    this.relayConfig = selection.config;
    this.currentRelayScope = scope;
    this.legacyRelayScope = selection.legacyScope;
    this.knownHosts.clear();
    this.loadDevices();
    this.listenForShareRequests();
  }

  private listenForShareRequests(): void {
    if (this.relayConfig) {
      this.hostShare?.listen(this.relayConfig);
    }
  }

  private openRelaySettings(): void {
    this.stopCodeEditing();
    this.relayAddress = this.relayConfig?.server ?? '';
    this.relayFingerprint = this.relayConfig?.fingerprint ?? '';
    this.relaySettingsProblem = '';
    this.importLegacyDevices = false;
    this.relaySettingsOpen = true;
  }

  private closeRelaySettings(): void {
    this.stopRelayCheck();
    this.relaySettingsOpen = !this.relayConfig;
  }

  private createController(config: RelayConfig, identity: string): number {
    return airhand.start(JSON.stringify({
      server: config.server, fingerprint: config.fingerprint, name: 'Airhand 鸿蒙', os: 'harmony', identity: identity || null
    }));
  }

  private start(): void {
    const config = this.relayConfig;
    if (!config || this.handle !== 0) {
      return;
    }
    this.relay = 'connecting';
    this.relayProblem = '';
    try {
      this.handle = this.createController(config, this.readSetting(this.relayKey('identity')));
      if (this.handle > 0) {
        this.pump();
        this.startPolling();
        return;
      }
    } catch {
      this.handle = 0;
    }
    this.handle = 0;
    this.relay = 'disconnected';
    this.relayProblem = '中继连接服务启动失败';
  }

  private stopController(): void {
    if (this.handle !== 0) {
      const handle = this.handle;
      this.handle = 0;
      airhand.stop(handle);
    }
  }

  private checkRelaySettings(): void {
    if (this.checkingRelay || !this.store) {
      return;
    }
    const server = normalizeRelayAddress(this.relayAddress);
    if (!server) {
      this.relaySettingsProblem = '请输入有效的主机名或 IP 地址及端口';
      return;
    }
    const fingerprint = normalizeRelayFingerprint(this.relayFingerprint);
    if (!fingerprint) {
      this.relaySettingsProblem = '请输入 64 位十六进制 SHA-256 指纹';
      return;
    }
    if (server === this.relayConfig?.server && fingerprint === this.relayConfig.fingerprint &&
      this.relay === 'connected') {
      this.closeRelaySettings();
      return;
    }
    this.relaySettingsProblem = '';
    try {
      const config: RelayConfig = { server: server, fingerprint: fingerprint };
      const scope = relayScope(config);
      const legacyScope = !this.relayConfig && this.canImportLegacyDevices && this.importLegacyDevices ?
        scope : this.legacyRelayScope;
      const identity = this.readSetting(this.relayKey('identity', scope, legacyScope));
      const handle = this.createController(config, identity);
      if (handle <= 0) {
        this.relaySettingsProblem = '无法启动中继连接，请重试';
        return;
      }
      this.pendingRelay = { handle: handle, selection: { config: config, legacyScope: legacyScope },
        scope: scope, deadline: Date.now() + RELAY_CHECK_TIMEOUT_MS, identity: identity };
      this.checkingRelay = true;
      this.startPolling();
    } catch {
      this.relaySettingsProblem = '无法启动中继连接，请重试';
    }
  }

  private stopRelayCheck(): void {
    const pending = this.pendingRelay;
    this.pendingRelay = undefined;
    this.checkingRelay = false;
    if (pending) {
      airhand.stop(pending.handle);
    }
    if (this.handle === 0) {
      this.stopPolling();
    }
  }

  private failRelayCheck(message: string): void {
    this.stopRelayCheck();
    this.relaySettingsProblem = message;
  }

  private pollRelayCheck(): void {
    const pending = this.pendingRelay;
    if (!pending) {
      return;
    }
    if (Date.now() >= pending.deadline) {
      this.failRelayCheck('中继连接超时，请核对地址与网络');
      return;
    }
    for (let index = 0; index < 12; index++) {
      const raw = airhand.pollEvent(pending.handle);
      if (!raw) {
        return;
      }
      const event = JSON.parse(raw) as ServiceEvent;
      if (event.type === 'identity' && event.key && /^[a-f0-9]{64}$/i.test(event.key)) {
        pending.identity = event.key;
      } else if (event.type === 'server' && event.state?.state === 'connected') {
        this.saveVerifiedRelay(pending);
        return;
      } else if (event.type === 'server' && event.state?.state === 'disconnected') {
        this.failRelayCheck(problemText(event.state.reason));
        return;
      }
    }
  }

  private saveVerifiedRelay(pending: PendingRelay): void {
    const store = this.store;
    if (!store) {
      this.failRelayCheck('无法保存中继设置');
      return;
    }
    const previous = this.readSetting(RELAY_SELECTION_KEY);
    try {
      store.putSync(RELAY_SELECTION_KEY, JSON.stringify(pending.selection));
      store.flushSync();
    } catch {
      try {
        if (previous) {
          store.putSync(RELAY_SELECTION_KEY, previous);
        } else {
          store.deleteSync(RELAY_SELECTION_KEY);
        }
      } catch {
        // The old controller remains active if the preference store is unavailable.
      }
      this.failRelayCheck('无法保存中继设置，请重试');
      return;
    }
    this.pendingRelay = undefined;
    this.checkingRelay = false;
    this.closeSession();
    this.closeCodePage();
    this.onCodeChanged('');
    this.manageDevices = false;
    this.forgetCode = '';
    this.hostShare?.stop();
    this.stopController();
    this.handle = pending.handle;
    this.activateRelay(pending.selection, pending.scope);
    this.relay = 'connected';
    this.relayProblem = '';
    this.relaySettingsOpen = false;
    if (pending.identity) {
      this.handleServiceEvent({ type: 'identity', key: pending.identity });
    }
  }

  private startPolling(): void {
    if (this.pollTimer < 0) {
      this.pollTimer = setInterval(() => this.pump(), 50);
    }
  }

  private stopPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private pump(): void {
    this.pollRelayCheck();
    if (this.handle === 0) {
      return;
    }
    for (let index = 0; index < 12; index++) {
      const event = airhand.pollEvent(this.handle);
      if (!event) {
        break;
      }
      this.handleServiceEvent(JSON.parse(event) as ServiceEvent);
    }
    for (let index = 0; index < 12 && this.surfaceReady; index++) {
      const event = airhand.pollSessionEvent(this.handle);
      if (!event) {
        break;
      }
      this.handleSessionEvent(JSON.parse(event) as SessionEvent);
    }
  }

  private handleServiceEvent(event: ServiceEvent): void {
    if (event.type === 'identity' && event.key && /^[a-f0-9]{64}$/i.test(event.key)) {
      try {
        this.store?.putSync(this.relayKey('identity'), event.key);
        this.flushSettings();
      } catch {
        this.storageProblem = '本机身份暂时无法保存';
      }
    } else if (event.type === 'server' && event.state) {
      this.relay = event.state.state;
      this.relayProblem = event.state.reason ? problemText(event.state.reason) : '';
      if (this.relay === 'connected') {
        // 连上（或者重连上）中继：重新问一遍谁在线
        this.syncPresence();
        if (this.phase === 'reconnecting') {
          this.scheduleReconnect(0);
        }
      } else {
        // 断了就不该拿旧快照说谁在线
        this.watchedGeneration = 0;
        this.onlineCodes = [];
        this.offlineCodes = [];
      }
    } else if (event.type === 'hostOnline' && event.code === Number(this.activeCode) && this.phase === 'waiting') {
      this.scheduleReconnect(0);
    } else if (event.type === 'devicePresence') {
      if (event.generation !== this.watchedGeneration) {
        // 之前的订阅：那时还没有现在这台设备，丢掉
        return;
      }
      this.onlineCodes = (event.online ?? []).map((code: number) => String(code).padStart(6, '0'));
      this.offlineCodes = (event.offline ?? []).map((code: number) => String(code).padStart(6, '0'));
    }
  }

  private onCodeChanged(value: string): void {
    this.code = value.replace(/[^0-9]/g, '').slice(0, 6);
    this.codeCaret = Math.min(this.codeCaret, this.code.length);
    this.problem = '';
    this.confirmIdentity = false;
    if (this.code !== this.pairingFor) {
      this.pairingFor = '';
      this.pairing = '';
    }
  }

  private replaceIdentity(): void {
    if (!this.confirmIdentity) {
      this.confirmIdentity = true;
      return;
    }
    try {
      this.store?.deleteSync(this.relayKey(`host_${this.code}`));
      this.knownHosts.delete(this.code);
      this.devices = this.devices.filter((device: SavedDevice) => device.code !== this.code);
      this.persistDevices();
      this.changedHostCode = '';
      this.problem = '已移除旧身份。连接前请核对电脑上的控制码。';
    } catch {
      this.storageProblem = '无法移除旧设备身份';
    }
    this.confirmIdentity = false;
  }

  private async connect(reconnecting: boolean = false): Promise<void> {
    const code = reconnecting ? this.activeCode : this.code;
    if (this.relay !== 'connected' || code.length !== 6 || this.handle === 0) {
      return;
    }
    if (code === this.shareStatus.code) {
      this.problem = '这是本机控制码。请输入要连接的设备的控制码。';
      this.codePageOpen = !this.hasDeviceColumns();
      return;
    }
    this.clearRetry();
    const record = reconnecting && this.activeHost?.code === code ? this.activeHost : this.readHost(code);
    if (!reconnecting) {
      this.viewOnly = false;
      this.activeCode = code;
      this.activeHost = undefined;
      this.retainActiveHost = this.rememberDevice || record !== undefined;
      this.retryCount = 0;
    }
    const generation = ++this.connectGeneration;
    const handle = this.handle;
    this.problem = '';
    this.phase = reconnecting ? 'reconnecting' : 'connecting';
    try {
      const response = await airhand.call(handle, JSON.stringify({
        cmd: 'connect', code: code, resume: record?.resume ?? null, hostKey: record?.hostKey ?? null,
        pairing: !reconnecting && this.pairingFor === code && this.pairing ? this.pairing : null,
        // 握手必须明确说这是哪种会话；缺了它新版核心直接拒绝，不会退回桌面控制。
        mode: DESKTOP_MODE,
        failures: this.retryFailures,
        audio: this.visible && this.soundEnabled,
        settings: this.remoteQuality(this.selectedPreset(), record?.directTouch === true)
      }));
      const reply = JSON.parse(response) as ConnectReply;
      if (generation !== this.connectGeneration || handle !== this.handle) {
        if (reply.ok && handle === this.handle) {
          this.disconnectNative(handle, reply.ok.sid);
        }
        return;
      }
      if (reply.ok) {
        this.sid = reply.ok.sid;
        this.hostName = reply.ok.hostName || code;
        this.safety = reply.ok.safety;
        this.direct = record?.hostKey === reply.ok.hostKey && record?.directTouch === true;
        this.saveHost(reply.ok);
        this.pairing = '';
        this.pairingFor = '';
        this.changedHostCode = '';
        this.confirmIdentity = false;
        this.retryCount = 0;
        this.retryFailures = 0;
        this.closeCodePage();
        this.code = '';
        this.phase = 'live';
        this.attachSurface();
      } else {
        this.connectFailed(code, reply.err, reconnecting);
      }
    } catch {
      if (generation === this.connectGeneration) {
        this.connectFailed(code, undefined, reconnecting);
      }
    }
  }

  private connectFailed(code: string, problem: Problem | undefined, reconnecting: boolean): void {
    this.problem = problemText(problem);
    switch (problem?.kind) {
      case 'pairingRequired':
      case 'pairingFailed':
      case 'pairingUnavailable':
        this.pairingFor = code;
        this.pairing = '';
        break;
      case 'hostKeyChanged':
        this.changedHostCode = code;
        this.pairingFor = '';
        break;
      case 'hostOffline':
        this.phase = 'waiting';
        this.scheduleReconnect(8000);
        return;
      case 'kicked': {
        const record = this.readHost(code);
        if (record?.resume) {
          record.resume = null;
          try {
            this.store?.putSync(this.relayKey(`host_${code}`), JSON.stringify(record));
            this.flushSettings();
          } catch {
            this.storageProblem = '设备记录暂时无法保存';
          }
        }
        break;
      }
      default:
        // 重连策略由核心给（见 `Retry`），界面不再自己数次数。
        if (this.followRecovery(problem?.recovery, reconnecting)) {
          return;
        }
        break;
    }
    this.code = code;
    this.codePageOpen = this.codePageOpen || !this.hasDeviceColumns();
    this.phase = 'idle';
  }

  /// 按核心给的 `Retry` 决定要不要再试；返回 true 表示已经排上了重试。
  private followRecovery(recovery: Retry | undefined, reconnecting: boolean): boolean {
    switch (recovery?.action) {
      case 'whenOnline':
        this.phase = 'waiting';
        this.scheduleReconnect(8000);
        return true;
      case 'after': {
        if (!reconnecting && this.retryFailures >= 4) {
          return false;
        }
        this.retryFailures = recovery.failures ?? (this.retryFailures + 1);
        this.phase = 'reconnecting';
        this.scheduleReconnect(recovery.delayMs ?? 1000);
        return true;
      }
      default:
        return false;
    }
  }

  private scheduleReconnect(delayMs: number): void {
    this.clearRetry();
    if (!this.visible) {
      return;
    }
    this.retryTimer = setTimeout(() => {
      this.retryTimer = -1;
      if (this.relay === 'connected') {
        this.connect(true);
      } else if (this.phase === 'waiting' || this.phase === 'reconnecting') {
        this.scheduleReconnect(8000);
      }
    }, delayMs);
  }

  private clearRetry(): void {
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
  }

  private async disconnectNative(handle: number, sid: number): Promise<void> {
    try {
      await airhand.call(handle, JSON.stringify({ cmd: 'disconnect', sid: sid }));
    } catch {
      // The service may have already stopped.
    }
  }

  private onPhaseChanged(): void {
    const context = this.getUIContext().getHostContext();
    if (context) {
      setAirhandSessionLive(context, this.phase === 'live');
    }
    this.syncAudio();
  }

  private syncAudio(): void {
    const handle = this.handle;
    const sid = this.sid;
    const enabled = this.visible && this.phase === 'live' && sid !== 0 && this.soundEnabled;
    if (!handle) {
      return;
    }
    airhand.setAudio(handle, enabled);
    if (sid === 0) {
      return;
    }
    this.soundUpdate = this.soundUpdate.then(async (): Promise<void> => {
      if (this.handle === handle && this.sid === sid) {
        const result = JSON.parse(await airhand.call(handle, JSON.stringify({ cmd: 'audio', sid: sid, enabled: enabled }))) as ConnectReply;
        if (result.err && this.sid === sid && enabled) {
          this.soundNotice = '声音请求发送失败，请重试';
        }
      }
    }).catch(() => {});
  }

  private setSessionOrientation(orientation: window.Orientation): void {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    this.orientationUpdate = this.orientationUpdate.then(async (): Promise<void> => {
      const mainWindow = await window.getLastWindow(context);
      await mainWindow.setPreferredOrientation(orientation);
    }).catch(() => {});
  }

  private rotateSession(): void {
    this.cancelDictation();
    this.cancelGesture(true);
    this.orientationChanged = true;
    this.setSessionOrientation(this.wide ? window.Orientation.PORTRAIT : window.Orientation.LANDSCAPE);
  }

  private toggleSound(): void {
    this.soundEnabled = !this.soundEnabled;
    this.soundNotice = '';
    this.syncAudio();
  }

  private attachSurface(): void {
    if (this.handle === 0 || this.sid === 0 || this.surfaceReady || !this.surfaceId || this.phase !== 'live') {
      return;
    }
    try {
      // 代次一起交给媒体线程：换源之后旧代次的帧不能再喂给新解码器。
      this.surfaceReady = airhand.attach(this.handle, this.sid, this.surfaceId, this.currentGeneration);
    } catch {
      this.surfaceReady = false;
    }
    if (!this.surfaceReady) {
      this.captureNotice = '无法打开远程画面，请断开后重新连接';
    } else {
      this.attachedGeneration = this.currentGeneration;
    }
  }

  private detachSurface(): void {
    if (this.surfaceReady && this.handle !== 0) {
      airhand.detach(this.handle);
    }
    this.surfaceReady = false;
    this.attachedGeneration = -1;
    this.hasFrames = false;
  }

  private closeSession(): void {
    this.connectGeneration++;
    this.clearRetry();
    this.closeKeyboard();
    this.cancelDictation();
    this.typingTarget = undefined;
    this.typingNotice = '';
    if (this.orientationChanged) {
      this.orientationChanged = false;
      this.setSessionOrientation(window.Orientation.UNSPECIFIED);
    }
    this.cancelGesture(true);
    const sid = this.sid;
    this.sid = 0;
    this.soundEnabled = false;
    this.soundNotice = '';
    this.detachSurface();
    if (this.handle !== 0 && sid !== 0) {
      this.disconnectNative(this.handle, sid);
    }
    this.phase = 'idle';
    this.activeCode = '';
    this.activeHost = undefined;
    this.devicesOpen = false;
    this.dismissSessionSheet();
    this.problem = '';
    this.stats = '';
    this.captureNotice = '';
    this.inputNotice = '';
    this.videoWidth = 0;
    this.videoHeight = 0;
    this.resetViewport();
    this.viewOnly = false;
    this.hostTouch = false;
    this.clipboardText = '';
    this.clipboardStatus = '';
    this.clipboardPending = false;
    this.pictureProblem = '';
    this.displays = [];
    this.currentDisplay = -1;
    this.currentGeneration = 0;
    this.attachedGeneration = -1;
    if (this.fitTimer !== -1) {
      clearTimeout(this.fitTimer);
      this.fitTimer = -1;
    }
    this.requestedFit = -1;
    this.clearDisplayRequest();
    this.qualityPending = false;
  }

  private handleSessionEvent(event: SessionEvent): void {
    switch (event.type) {
      case 'hello':
        if (this.hostTouch !== (event.touch === true)) {
          this.cancelGesture(true);
          this.hostTouch = event.touch === true;
        }
        if (event.hostname) {
          this.hostName = event.hostname;
        }
        this.updateDisplays(event);
        break;
      case 'displays':
        this.updateDisplays(event);
        break;
      case 'encoder':
      case 'stats':
        if ((event.type === 'stats' || event.stream === 0) && event.width && event.height) {
          if (this.videoWidth !== event.width || this.videoHeight !== event.height) {
            this.updateVideoSize(event.width, event.height);
          }
        }
        if (event.type === 'stats') {
          this.hasFrames = this.hasFrames || (event.frames ?? 0) > 0;
          const route = event.direct ? '直连' : '中继';
          const latency = event.rttMs != null ? ` · ${Math.round(event.rttMs)} ms` : '';
          this.stats = `${route} · ${Math.round(event.fps ?? 0)} FPS${latency}`;
        }
        break;
      case 'clipboard': {
        const text = event.text ?? '';
        if (this.clipboardText !== text) {
          this.clipboardText = text;
          this.clipboardStatus = '';
        }
        break;
      }
      case 'notice':
        this.updateNotice(event.notice);
        break;
      case 'rivFailed':
        // 原生层画不出 RIV（GL 上下文或纹理出错）：这台设备改用 H.264
        this.fallbackCodec();
        break;
      case 'closed': {
        const code = this.activeCode;
        const soundEnabled = this.soundEnabled;
        const viewOnly = this.viewOnly;
        const activeHost = this.activeHost;
        const devicesOpen = this.devicesOpen;
        this.closeSession();
        this.problem = problemText(event.reason ?? { kind: 'sessionEnded' });
        if (event.recovery?.action === 'after' || event.recovery?.action === 'whenOnline') {
          this.activeCode = code;
          this.activeHost = activeHost;
          this.devicesOpen = devicesOpen;
          this.soundEnabled = soundEnabled;
          this.viewOnly = viewOnly;
          if (this.followRecovery(event.recovery, true)) {
            break;
          }
        }
        this.code = code;
        this.codePageOpen = !this.hasDeviceColumns();
        break;
      }
    }
  }

  private selectedPreset(): VideoPreset {
    return VIDEO_PRESETS.find((item: VideoPreset) => item.id === this.videoPreset) ?? VIDEO_PRESETS[1];
  }

  private remoteQuality(preset: VideoPreset, directTouch: boolean): QualitySettings {
    const settings = preset.settings;
    return { fps: settings.fps, bitrateKbps: settings.bitrateKbps,
      // 原画不受限；适应屏幕时这个值只是画质上限，真正的上限在 `view` 里按手机屏幕算
      maxShort: this.resolutionMode === 'native' ? 0 : settings.maxShort,
      adaptive: settings.adaptive, codec: this.videoCodec, drawCursor: !directTouch,
      rivVideoMask: settings.rivVideoMask };
  }

  /// 「适应屏幕」要的短边上限：画面在手机上占多少物理像素（再乘当前缩放）；`native` 时是 0。
  private fitShort(): number {
    if (this.resolutionMode === 'native') {
      return 0;
    }
    const shortSide = Math.min(this.canvasWidth, this.canvasHeight);
    if (!(shortSide > 0)) {
      return 0;
    }
    const density = displayManager.getDefaultDisplaySync().densityPixels;
    const pixels = shortSide * (density > 0 ? density : 1) * this.zoom;
    return Math.round(Math.min(4096, Math.max(240, pixels)));
  }

  /// 画面大小、旋转、缩放或分辨率模式变了：等 400 ms 稳定之后再要一次
  private scheduleViewFit(): void {
    if (this.fitTimer !== -1) {
      clearTimeout(this.fitTimer);
      this.fitTimer = -1;
    }
    if (this.phase !== 'live') {
      return;
    }
    this.fitTimer = setTimeout(() => {
      this.fitTimer = -1;
      this.applyViewFit();
    }, 400);
  }

  /// 按现在的取景要一次传输分辨率。被控端和画质设置里的上限取较严的，所以这里只是再收一收。
  private applyViewFit(): void {
    if (this.phase !== 'live' || this.sid === 0 || this.currentDisplay < 0) {
      return;
    }
    const maxShort = this.fitShort();
    if (maxShort === this.requestedFit) {
      return;
    }
    const sid = this.sid;
    const streams: StreamView[] = [{ display: this.currentDisplay, maxShort: maxShort }];
    this.requestedFit = maxShort;
    this.pictureCommand(JSON.stringify({
      cmd: 'view', sid: sid, streams: streams
    })).then((ok: boolean) => {
      if (!ok && this.sid === sid) {
        // 没成功就别记住这次，下次变化还会再要
        this.requestedFit = -1;
      }
    }).catch(() => {
      this.requestedFit = -1;
    });
  }

  private setResolutionMode(mode: string): void {
    if (this.resolutionMode === mode) {
      return;
    }
    this.resolutionMode = mode;
    this.requestedFit = -1;
    try {
      this.store?.putSync('resolution_mode', mode);
      this.flushSettings();
    } catch {
      this.storageProblem = '画质设置暂时无法保存';
    }
    if (this.phase === 'live' && this.sid !== 0) {
      // 上限（画质设置）变了要重新协商，尺寸也要重新要
      const sid = this.sid;
      this.pictureCommand(JSON.stringify({ cmd: 'settings', sid: sid,
        settings: this.remoteQuality(this.selectedPreset(), this.direct) })).then((ok: boolean) => {
        if (!ok && this.sid === sid) {
          this.pictureProblem = '分辨率设置未生效，请重试';
        }
      }).catch(() => {});
      this.applyViewFit();
    }
  }

  /// 原生层画不出无损桌面：改用 H.264 并记住，下次连接不再先试一遍。
  private fallbackCodec(): void {
    if (this.videoCodec === 'h264') {
      return;
    }
    this.videoCodec = 'h264';
    this.pictureProblem = '这台设备无法显示无损画面，已改用 H.264';
    try {
      this.store?.putSync('video_codec', this.videoCodec);
      this.flushSettings();
    } catch {
      this.storageProblem = '画质设置暂时无法保存';
    }
    const sid = this.sid;
    if (this.phase !== 'live' || sid === 0) {
      return;
    }
    this.pictureCommand(JSON.stringify({ cmd: 'settings', sid: sid,
      settings: this.remoteQuality(this.selectedPreset(), this.direct) }));
  }

  private async changePreset(preset: VideoPreset): Promise<void> {
    if (this.phase !== 'live' || this.qualityPending || preset.id === this.videoPreset) {
      return;
    }
    const sid = this.sid;
    this.pictureProblem = '';
    this.qualityPending = true;
    const ok = await this.pictureCommand(JSON.stringify({ cmd: 'settings', sid: sid,
      settings: this.remoteQuality(preset, this.direct) }));
    if (sid !== this.sid) {
      return;
    }
    this.qualityPending = false;
    if (!ok) {
      this.pictureProblem = '画质未切换，请重试';
      return;
    }
    this.videoPreset = preset.id;
    try {
      this.store?.putSync('video_preset', preset.id);
      this.flushSettings();
    } catch {
      this.storageProblem = '画质设置暂时无法保存';
    }
  }

  /// `hello` / `displays` 都带 `shown`（每一路看哪个显示器、哪个代次）。本客户端只看第 0 路，
  /// 映射一变就要撤掉旧解码器、按新代次重建，然后回 `viewReady` ——被控端在收到它之前不发新代次的画面。
  private updateDisplays(event: SessionEvent): void {
    this.displays = event.displays ?? this.displays;
    const shown = event.shown ?? [];
    if (shown.length === 0) {
      this.currentDisplay = -1;
      this.currentGeneration = 0;
      return;
    }
    const binding = shown[0];
    const moved = this.currentDisplay !== binding.display || this.currentGeneration !== binding.generation;
    if (moved) {
      if (this.currentDisplay >= 0) {
        this.closeKeyboard();
        this.cancelDictation();
        this.typingTarget = undefined;
        this.cancelGesture(true);
        this.resetViewport();
      }
      this.currentDisplay = binding.display;
      this.currentGeneration = binding.generation;
      if (this.pendingDisplay === binding.display) {
        this.clearDisplayRequest();
      }
    }
    this.confirmView(shown, moved);
  }

  /// 界面已经撤掉旧解码器和输出了：按新代次重新接上媒体，再回 `viewReady`。
  private confirmView(shown: DisplayStream[], moved: boolean): void {
    if (this.handle === 0 || this.sid === 0 || this.phase !== 'live') {
      return;
    }
    if (moved && this.surfaceReady && this.attachedGeneration !== this.currentGeneration) {
      this.detachSurface();
      this.attachSurface();
    }
    this.pictureCommand(JSON.stringify({ cmd: 'viewReady', sid: this.sid, shown: shown }));
    // 新的一路画面：按现在的取景重新要一次传输分辨率
    this.requestedFit = -1;
    this.scheduleViewFit();
  }

  private clearDisplayRequest(): void {
    if (this.displayTimer !== -1) {
      clearTimeout(this.displayTimer);
      this.displayTimer = -1;
    }
    this.pendingDisplay = -1;
  }

  private async changeDisplay(display: RemoteDisplay): Promise<void> {
    if (this.phase !== 'live' || this.pendingDisplay >= 0 || display.index === this.currentDisplay) {
      return;
    }
    this.cancelGesture(true);
    const sid = this.sid;
    this.pictureProblem = '';
    this.pendingDisplay = display.index;
    this.displayTimer = setTimeout(() => {
      this.clearDisplayRequest();
      this.pictureProblem = '电脑暂未确认切换显示器';
    }, 4000);
    // 新版核心没有 `display` 命令：要看哪几路画面统一走 `view`（每路带短边上限，0 = 不限）。
    const streams: StreamView[] = [{ display: display.index, maxShort: this.fitShort() }];
    const ok = await this.pictureCommand(JSON.stringify({ cmd: 'view', sid: sid, streams: streams }));
    if (!ok && this.sid === sid && this.pendingDisplay === display.index) {
      this.clearDisplayRequest();
      this.pictureProblem = '显示器未切换，请重试';
    }
  }

  private async pictureCommand(command: string): Promise<boolean> {
    try {
      const reply = JSON.parse(await airhand.call(this.handle, command)) as ConnectReply;
      return reply.err === undefined;
    } catch {
      return false;
    }
  }

  private updateNotice(notice?: HostNotice): void {
    switch (notice?.kind) {
      case 'captureFailed':
        this.captureNotice = notice.detail === 'Waiting for screen sharing confirmation on the HarmonyOS device' ?
          '等待对方在鸿蒙设备上确认共享屏幕' : '对方设备无法采集当前画面';
        break;
      case 'captureRecovered': this.captureNotice = ''; break;
      case 'audioFailed': this.soundNotice = '电脑暂时无法共享声音'; break;
      case 'audioRecovered': this.soundNotice = ''; break;
      case 'noDisplays': this.captureNotice = '电脑没有可用的显示器'; break;
      case 'missingPermissions':
        this.captureNotice = notice?.screen ? '请在电脑上授予 Airhand 屏幕录制权限' : '';
        this.inputNotice = notice?.input ? '请在电脑上授予 Airhand 辅助功能权限' : '';
        break;
    }
  }

  private send(events: InputEvent[]): void {
    if (this.viewOnly && events.some((event: InputEvent) => event.type !== 'releaseAll')) {
      return;
    }
    if (this.handle !== 0 && this.sid !== 0 && this.surfaceReady) {
      airhand.sendInput(this.handle, JSON.stringify({ cmd: 'input', sid: this.sid, events: events }));
    }
  }

  private canSendRemoteInput(): boolean {
    return this.visible && this.phase === 'live' && this.surfaceReady && !this.devicesOpen &&
      !this.viewOnly && !this.inputNotice && this.pendingDisplay < 0;
  }

  private keyboardAvailable(): boolean {
    return !this.sessionSheet && this.canSendRemoteInput();
  }

  private showSessionSheet(sheet: SessionSheet): void {
    this.closeKeyboard();
    this.cancelDictation();
    this.cancelGesture(true);
    this.switchCode = '';
    this.sessionSheet = sheet;
  }

  private dismissSessionSheet(): void {
    this.sessionSheet = '';
    this.switchCode = '';
  }

  private toggleViewOnly(): void {
    this.cancelGesture(true);
    this.closeKeyboard();
    this.dismissSessionSheet();
    this.viewOnly = !this.viewOnly;
    this.feedback.pulse(15);
  }

  private async switchControlMode(): Promise<void> {
    if (this.phase !== 'live' || this.qualityPending) {
      return;
    }
    this.cancelGesture(true);
    const sid = this.sid;
    const nextDirect = !this.direct;
    this.pictureProblem = '';
    this.qualityPending = true;
    const ok = await this.pictureCommand(JSON.stringify({ cmd: 'settings', sid: sid,
      settings: this.remoteQuality(this.selectedPreset(), nextDirect) }));
    if (sid !== this.sid) {
      return;
    }
    this.qualityPending = false;
    if (!ok) {
      this.pictureProblem = '操控方式未切换，请重试';
      return;
    }
    this.typingTarget = undefined;
    this.direct = nextDirect;
    this.feedback.pulse(15);
    if (this.activeHost) {
      this.activeHost.directTouch = this.direct;
    }
    const record = this.readHost(this.activeCode);
    if (record) {
      record.directTouch = this.direct;
      this.devices = this.devices.map((device: SavedDevice) => {
        return device.code === record.code ? { code: device.code, name: device.name, directTouch: this.direct } : device;
      });
      try {
        this.store?.putSync(this.relayKey(`host_${record.code}`), JSON.stringify(record));
        this.flushSettings();
      } catch {
        this.storageProblem = '操控方式暂时无法保存';
      }
    }
  }

  private switchToolbarSide(): void {
    this.cancelGesture(true);
    this.leftHanded = !this.leftHanded;
    try {
      this.store?.putSync('toolbar_side', this.leftHanded ? 'left' : 'right');
      this.flushSettings();
    } catch {
      this.storageProblem = '工具栏位置暂时无法保存';
    }
  }

  private async sendClipboard(): Promise<void> {
    if (!this.visible || this.sessionSheet !== 'clipboard' || this.viewOnly || this.phase !== 'live' || this.clipboardPending || !this.sid) {
      return;
    }
    const sid = this.sid;
    const handle = this.handle;
    this.clipboardPending = true;
    this.clipboardStatus = '';
    try {
      const data = await pasteboard.getSystemPasteboard().getData();
      if (sid !== this.sid || handle !== this.handle || !this.visible || this.sessionSheet !== 'clipboard' || this.viewOnly) {
        return;
      }
      const text = data.getPrimaryText();
      if (!text) {
        this.clipboardStatus = '手机剪贴板没有纯文字';
        return;
      }
      if (new util.TextEncoder().encodeInto(text).length > MAX_CLIPBOARD_BYTES) {
        this.clipboardStatus = '文字超过 1 MB，请分段发送';
        return;
      }
      const reply = JSON.parse(await airhand.call(handle, JSON.stringify({ cmd: 'clipboard', sid: sid, text: text }))) as ConnectReply;
      if (this.sid === sid && this.handle === handle) {
        this.clipboardStatus = reply.err ? '发送失败，请重试' : '文字已提交发送';
      }
    } catch {
      if (this.sid === sid && this.handle === handle) {
        this.clipboardStatus = '无法读取或发送剪贴板，请重试';
      }
    } finally {
      if (this.sid === sid && this.handle === handle) {
        this.clipboardPending = false;
      }
    }
  }

  private async copyRemoteClipboard(): Promise<void> {
    if (!this.visible || this.sessionSheet !== 'clipboard' || this.phase !== 'live' || !this.clipboardText) {
      return;
    }
    const sid = this.sid;
    const text = this.clipboardText;
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      if (sid === this.sid) {
        this.clipboardStatus = '已复制到手机';
      }
    } catch {
      if (sid === this.sid) {
        this.clipboardStatus = '无法复制到手机，请重试';
      }
    }
  }

  private toggleKeyboard(): void {
    if (this.keyboardOpen) {
      this.closeKeyboard();
      return;
    }
    if (!this.keyboardAvailable()) {
      return;
    }
    this.typingNotice = '';
    this.cancelDictation();
    this.cancelGesture(true);
    const sid = this.sid;
    this.typingPictureWidth = this.pictureWidth() * this.zoom;
    this.keyboardOpen = true;
    this.remoteIme.open({
      onText: (text: string) => {
        if (this.keyboardOpen && this.sid === sid) {
          this.insertRemoteText(text);
        }
      },
      onKey: (code: string, count: number) => {
        if (this.keyboardOpen && this.sid === sid) {
          this.sendImeKey(code, count);
        }
      },
      onClosed: () => {
        if (this.sid === sid) {
          this.clearKeyboardState();
        }
      },
      onError: () => {
        if (this.sid === sid) {
          this.clearKeyboardState();
          this.typingNotice = '无法打开手机输入法，请重试';
        }
      }
    });
  }

  private clearKeyboardState(): void {
    this.keyboardOpen = false;
    this.typingPictureWidth = 0;
  }

  private closeKeyboard(): void {
    if (this.keyboardOpen) {
      this.clearKeyboardState();
      this.remoteIme.close();
    }
  }

  private insertRemoteText(text: string): void {
    if (this.keyboardAvailable() && text) {
      this.send([{ type: 'text', text: text }]);
    }
  }

  private sendImeKey(code: string, count: number): void {
    if (!this.keyboardAvailable() || count < 1) {
      return;
    }
    const events: InputEvent[] = [];
    for (let i = 0; i < Math.min(64, count); i++) {
      events.push({ type: 'key', code: code, down: true }, { type: 'key', code: code, down: false });
    }
    this.send(events);
  }

  private startDictation(): void {
    if (this.voiceHeld || !this.keyboardAvailable()) {
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      return;
    }
    this.cancelDictation();
    const attempt = this.voiceAttempt;
    const sid = this.sid;
    const display = this.currentDisplay;
    this.voiceHeld = true;
    this.typingNotice = '';
    this.dictation.start(context, (text: string) => {
      if (attempt === this.voiceAttempt && sid === this.sid && display === this.currentDisplay) {
        this.voiceHeld = false;
        this.voiceRecording = false;
        this.insertRemoteText(text);
      }
    }, (message: string) => {
      if (attempt === this.voiceAttempt && sid === this.sid) {
        this.voiceHeld = false;
        this.voiceRecording = false;
        this.typingNotice = message;
      }
    }, () => {
      if (attempt === this.voiceAttempt && this.voiceHeld && sid === this.sid) {
        this.voiceRecording = true;
        this.feedback.pulse(12);
      }
    });
  }

  private finishDictation(): void {
    if (this.voiceHeld) {
      this.voiceHeld = false;
      this.voiceRecording = false;
      this.dictation.finish();
    }
  }

  private cancelDictation(): void {
    this.voiceAttempt++;
    this.voiceHeld = false;
    this.voiceRecording = false;
    this.dictation.cancel();
  }

  private click(button: string): void {
    this.cancelDictation();
    if (button === 'left') {
      this.typingTarget = undefined;
    }
    this.send([
      { type: 'mouseButton', button: button, down: true },
      { type: 'mouseButton', button: button, down: false }
    ]);
    this.feedback.pulse(8);
  }

  private releaseButton(): void {
    if (this.buttonHeld) {
      this.send([{ type: 'mouseButton', button: 'left', down: false }]);
      this.buttonHeld = false;
    }
  }

  private clearDragTimer(): void {
    if (this.dragTimer >= 0) {
      clearTimeout(this.dragTimer);
      this.dragTimer = -1;
    }
  }

  private cancelGesture(releaseAll: boolean): void {
    this.clearDragTimer();
    this.releaseButton();
    this.cancelRemoteTouches();
    this.directPinchScale = 0;
    this.directPanActive = false;
    if (releaseAll) {
      this.send([{ type: 'releaseAll' }]);
    }
    this.maxFingers = 0;
    this.previousCount = 0;
    this.primaryId = -1;
    this.gestureMoved = false;
    this.reduceFingers = false;
    this.scrollX = 0;
    this.scrollY = 0;
    this.carryX = 0;
    this.carryY = 0;
    this.pointerSpeed = 0;
    this.fingerSpan = 0;
    this.twoFingerAction = '';
  }

  private pictureWidth(): number {
    if (this.videoWidth <= 0 || this.videoHeight <= 0) {
      return Math.max(1, this.canvasWidth);
    }
    return Math.max(1, Math.min(this.canvasWidth, this.canvasHeight * this.videoWidth / this.videoHeight));
  }

  private pictureHeight(): number {
    if (this.videoWidth <= 0 || this.videoHeight <= 0) {
      return Math.max(1, this.canvasHeight);
    }
    return Math.max(1, Math.min(this.canvasHeight, this.canvasWidth * this.videoHeight / this.videoWidth));
  }

  private renderScale(): number {
    if (this.keyboardOpen && this.keyboardInset > 0 && this.typingTarget) {
      return Math.max(this.zoom, this.typingPictureWidth / this.pictureWidth());
    }
    return this.zoom;
  }

  private renderOffset(): ViewportOffset {
    const scale = this.renderScale();
    const point = this.typingTarget;
    if (!this.keyboardOpen || this.keyboardInset <= 0 || !point) {
      return { x: this.panX, y: this.panY };
    }
    const width = this.pictureWidth();
    const height = this.pictureHeight();
    const ratio = scale / this.zoom;
    const offset = clampOffset(this.canvasWidth, this.canvasHeight, width, height, scale,
      this.panX * ratio, this.panY * ratio);
    const frame = desktopFrame(this.canvasWidth, this.canvasHeight, width, height, scale, offset.x, offset.y);
    const shift = revealTypingPoint(this.canvasWidth, this.canvasHeight, frame, point);
    return { x: offset.x + shift.x, y: offset.y + shift.y };
  }

  private frame(): DesktopFrame {
    const offset = this.renderOffset();
    return desktopFrame(this.canvasWidth, this.canvasHeight, this.pictureWidth(), this.pictureHeight(),
      this.renderScale(), offset.x, offset.y);
  }

  private setViewport(zoom: number, x: number, y: number): void {
    const previousZoom = this.zoom;
    this.zoom = clamp(zoom, 1, 3);
    const pan = clampOffset(this.canvasWidth, this.canvasHeight, this.pictureWidth(), this.pictureHeight(),
      this.zoom, x, y);
    this.panX = pan.x;
    this.panY = pan.y;
    // 放大之后一个屏幕像素对应的画面像素更少：等手势停下来再要更清晰的画面
    if (this.zoom !== previousZoom) {
      this.scheduleViewFit();
    }
  }

  private keepViewportFocus(previousWidth: number, previousHeight: number): void {
    const pan = reframeOffset(previousWidth, previousHeight, this.pictureWidth(), this.pictureHeight(),
      this.panX, this.panY);
    this.setViewport(this.zoom, pan.x, pan.y);
  }

  private updateVideoSize(width: number, height: number): void {
    const previousWidth = this.pictureWidth();
    const previousHeight = this.pictureHeight();
    this.cancelGesture(true);
    this.videoWidth = width;
    this.videoHeight = height;
    this.keepViewportFocus(previousWidth, previousHeight);
  }

  private updateCanvasSize(area: Area): void {
    const width = Number(area.width);
    const height = Number(area.height);
    if (width > 0 && height > 0) {
      this.canvasLeft = Number(area.globalPosition.x);
      this.canvasTop = Number(area.globalPosition.y);
    }
    if (!(width > 0 && height > 0) ||
      (Math.abs(this.canvasWidth - width) < 1 && Math.abs(this.canvasHeight - height) < 1)) {
      return;
    }
    const previousWidth = this.pictureWidth();
    const previousHeight = this.pictureHeight();
    this.cancelGesture(true);
    this.canvasWidth = width;
    this.canvasHeight = height;
    this.keepViewportFocus(previousWidth, previousHeight);
    // 旋转、折叠、分屏之后画面大小变了：稳定下来再要一次合适的分辨率
    this.scheduleViewFit();
  }

  private resetViewport(): void {
    this.setViewport(1, 0, 0);
  }

  private mapView(): DesktopFrame {
    return visibleDesktop(this.canvasWidth, this.canvasHeight, this.frame());
  }

  private mapPosition(): ViewportOffset | undefined {
    return miniMapPosition(this.canvasWidth, this.canvasHeight, MAP_WIDTH, MAP_HEIGHT,
      this.canvasLeft, this.canvasTop, this.foldCreases, this.useSideToolbar() && !this.leftHanded);
  }

  private moveMiniMap(event: KeyEvent): void {
    if (event.type !== KeyType.Down) {
      return;
    }
    let dx = 0;
    let dy = 0;
    switch (event.keyCode) {
      case KeyCode.KEYCODE_DPAD_LEFT: dx = 1; break;
      case KeyCode.KEYCODE_DPAD_RIGHT: dx = -1; break;
      case KeyCode.KEYCODE_DPAD_UP: dy = 1; break;
      case KeyCode.KEYCODE_DPAD_DOWN: dy = -1; break;
      default: return;
    }
    event.stopPropagation();
    this.setViewport(this.zoom, this.panX + dx * this.canvasWidth * 0.15,
      this.panY + dy * this.canvasHeight * 0.15);
  }

  private navigateMiniMap(event: ClickEvent): void {
    this.cancelGesture(true);
    const desktop = this.miniMapDesktop();
    const x = clamp((event.x - desktop.left) / desktop.width, 0, 1);
    const y = clamp((event.y - desktop.top) / desktop.height, 0, 1);
    this.setViewport(this.zoom, (0.5 - x) * this.pictureWidth() * this.zoom,
      (0.5 - y) * this.pictureHeight() * this.zoom);
  }

  private toggleZoom(): void {
    this.cancelGesture(true);
    if (this.zoom > 1) {
      this.resetViewport();
    } else {
      this.setViewport(2, 0, 0);
    }
    this.feedback.pulse(12);
  }

  private directPosition(x: number, y: number): InputEvent {
    const point = this.remotePoint(x, y);
    return { type: 'mouseMove', x: point.x, y: point.y };
  }

  private startGesture(touch: TouchObject): void {
    this.gestureStarted = Date.now();
    this.lastMotionAt = this.gestureStarted;
    this.primaryId = touch.id;
    this.lastX = touch.x;
    this.lastY = touch.y;
    this.firstX = touch.x;
    this.firstY = touch.y;
    if (this.viewOnly) {
      return;
    }
    this.dragTimer = setTimeout(() => {
      this.dragTimer = -1;
      if (this.maxFingers === 1 && !this.gestureMoved) {
        this.send([{ type: 'mouseButton', button: 'left', down: true }]);
        this.buttonHeld = true;
        this.feedback.pulse(15);
      }
    }, 380);
  }

  private movePointer(dx: number, dy: number): void {
    if (this.viewOnly) {
      return;
    }
    const now = Date.now();
    const elapsed = Math.max(8, Math.min(48, now - this.lastMotionAt));
    this.lastMotionAt = now;
    const velocity = Math.hypot(dx, dy) * 1000 / elapsed;
    this.pointerSpeed = 0.55 * this.pointerSpeed + 0.45 * velocity;
    const gain = this.buttonHeld ? 1.35 : 1.2 + 2 * Math.min(1, this.pointerSpeed / 850);
    const precisionX = dx * gain + this.carryX;
    const precisionY = dy * gain + this.carryY;
    const stepX = Math.trunc(precisionX);
    const stepY = Math.trunc(precisionY);
    this.carryX = precisionX - stepX;
    this.carryY = precisionY - stepY;
    if (stepX !== 0 || stepY !== 0) {
      this.send([{ type: 'mouseDelta', dx: stepX, dy: stepY }]);
    }
  }

  private moveWheel(dx: number, dy: number): void {
    this.scrollX += dx * 3;
    this.scrollY += dy * 3;
    const stepX = Math.max(-32000, Math.min(32000, Math.trunc(this.scrollX)));
    const stepY = Math.max(-32000, Math.min(32000, Math.trunc(this.scrollY)));
    this.scrollX -= stepX;
    this.scrollY -= stepY;
    if (stepX !== 0 || stepY !== 0) {
      this.send([{ type: 'wheel', dx: -stepX, dy: stepY }]);
    }
  }

  private moveTwoFingers(x: number, y: number, span: number): void {
    if (!this.twoFingerAction) {
      const pinch = Math.abs(span - this.fingerSpan);
      const travel = Math.hypot(x - this.lastX, y - this.lastY);
      if (pinch >= Math.max(7, this.fingerSpan * 0.07) && pinch >= travel * 0.65) {
        this.twoFingerAction = 'zoom';
      } else if (travel >= 9 && travel > pinch * 1.4) {
        this.twoFingerAction = this.zoom > 1 || this.viewOnly ? 'zoom' : 'scroll';
      } else {
        return;
      }
    }
    this.gestureMoved = true;
    if (this.twoFingerAction === 'scroll') {
      this.moveWheel(x - this.lastX, y - this.lastY);
    } else {
      const zoom = clamp(this.zoom * (span / Math.max(1, this.fingerSpan)), 1, 3);
      const offset = zoomOffset(this.canvasWidth, this.canvasHeight, this.zoom, zoom,
        this.panX, this.panY, this.lastX, this.lastY, x, y);
      this.setViewport(zoom, offset.x, offset.y);
    }
    this.lastX = x;
    this.lastY = y;
    this.fingerSpan = span;
  }

  private finishTouch(): void {
    if (!this.viewOnly && !this.gestureMoved && !this.buttonHeld && Date.now() - this.gestureStarted < 380) {
      if (this.maxFingers === 1) {
        this.click('left');
      } else if (this.maxFingers === 2) {
        this.click('right');
      }
    }
    this.cancelGesture(false);
  }

  private acceptsCanvasGesture(): boolean {
    return this.visible && this.surfaceReady && this.phase === 'live' && !this.devicesOpen && !this.sessionSheet &&
      (this.viewOnly || !this.inputNotice) && this.pendingDisplay < 0;
  }

  private desktopTouchReady(): boolean {
    return this.direct && !this.hostTouch && !this.viewOnly && this.hasFrames && this.acceptsCanvasGesture();
  }

  private remotePoint(x: number, y: number): ViewportOffset {
    const frame = this.frame();
    return { x: clamp((x - frame.left) / frame.width, 0, 1), y: clamp((y - frame.top) / frame.height, 0, 1) };
  }

  private withinPicture(x: number, y: number): boolean {
    const frame = this.frame();
    return x >= frame.left && x <= frame.left + frame.width && y >= frame.top && y <= frame.top + frame.height;
  }

  private firstGestureFinger(event: GestureEvent): FingerInfo | undefined {
    return event.fingerInfos?.[0] ?? event.fingerList.find((finger: FingerInfo) => finger !== undefined);
  }

  private tapDesktop(event: GestureEvent, button: string): void {
    const finger = this.firstGestureFinger(event);
    if (finger && this.desktopTouchReady() && this.withinPicture(finger.localX, finger.localY)) {
      this.cancelDictation();
      const point = this.remotePoint(finger.localX, finger.localY);
      this.send([{ type: 'mouseMove', x: point.x, y: point.y },
        { type: 'mouseButton', button: button, down: true }, { type: 'mouseButton', button: button, down: false }]);
      if (button === 'left') {
        this.typingTarget = point;
      }
      this.feedback.pulse(8);
    }
  }

  private startDesktopDrag(event: GestureEvent): void {
    const finger = this.firstGestureFinger(event);
    if (!finger || !this.desktopTouchReady()) {
      return;
    }
    const x = finger.localX - event.offsetX;
    const y = finger.localY - event.offsetY;
    if (this.withinPicture(x, y)) {
      this.cancelDictation();
      this.send([this.directPosition(x, y),
        { type: 'mouseButton', button: 'left', down: true }, this.directPosition(finger.localX, finger.localY)]);
      this.buttonHeld = true;
    }
  }

  private updateDesktopDrag(event: GestureEvent): void {
    const finger = this.firstGestureFinger(event);
    if (this.buttonHeld && finger && this.desktopTouchReady()) {
      this.send([this.directPosition(finger.localX, finger.localY)]);
    }
  }

  private moveDesktopPan(event: GestureEvent): void {
    if (!this.directPanActive || !this.desktopTouchReady()) {
      return;
    }
    const dx = event.offsetX - this.lastX;
    const dy = event.offsetY - this.lastY;
    this.lastX = event.offsetX;
    this.lastY = event.offsetY;
    if (this.zoom > 1) {
      this.setViewport(this.zoom, this.panX + dx, this.panY + dy);
    } else {
      this.moveWheel(dx, dy);
    }
  }

  private startDesktopPan(event: GestureEvent): void {
    this.directPanActive = true;
    this.lastX = 0;
    this.lastY = 0;
    this.scrollX = 0;
    this.scrollY = 0;
    this.moveDesktopPan(event);
  }

  private startDesktopPinch(event: GestureEvent): void {
    if (!this.desktopTouchReady()) {
      return;
    }
    this.directPinchScale = 1;
    this.lastX = event.pinchCenterX;
    this.lastY = event.pinchCenterY;
    this.moveDesktopPinch(event);
  }

  private moveDesktopPinch(event: GestureEvent): void {
    if (!this.desktopTouchReady() || this.directPinchScale <= 0 || event.scale <= 0) {
      return;
    }
    const zoom = clamp(this.zoom * event.scale / this.directPinchScale, 1, 3);
    const x = event.pinchCenterX;
    const y = event.pinchCenterY;
    const offset = zoomOffset(this.canvasWidth, this.canvasHeight, this.zoom, zoom,
      this.panX, this.panY, this.lastX, this.lastY, x, y);
    this.setViewport(zoom, offset.x, offset.y);
    this.directPinchScale = event.scale;
    this.lastX = x;
    this.lastY = y;
  }

  private reserveContactId(): number {
    const used = new Set<number>();
    this.remoteContacts.forEach((contact: RemoteContact) => used.add(contact.id));
    for (let id = 0; id < MAX_TOUCH_POINTS; id++) {
      if (!used.has(id)) {
        return id;
      }
    }
    return -1;
  }

  private cancelRemoteTouches(): void {
    if (this.remoteContacts.size > 0) {
      const events: InputEvent[] = [];
      this.remoteContacts.forEach((contact: RemoteContact) => {
        events.push({ type: 'touch', id: contact.id, phase: 'cancel', x: contact.x, y: contact.y });
      });
      this.remoteContacts.clear();
      this.send(events);
    }
  }

  private forwardNativeTouch(event: TouchEvent): void {
    if (event.type === TouchType.Cancel) {
      this.cancelRemoteTouches();
      return;
    }
    if (!this.hasFrames || !this.direct || !this.hostTouch || this.viewOnly || !this.acceptsCanvasGesture()) {
      return;
    }
    const events: InputEvent[] = [];
    const phase: ContactPhase = event.type === TouchType.Down ? 'down' : event.type === TouchType.Up ? 'up' : 'move';
    const touches = event.type === TouchType.Move ? event.touches : event.changedTouches;
    for (const touch of touches) {
      const previous = this.remoteContacts.get(touch.id);
      if (phase === 'down' ? previous !== undefined || !this.withinPicture(touch.x, touch.y) : !previous) {
        continue;
      }
      const id = previous?.id ?? this.reserveContactId();
      if (id < 0) {
        continue;
      }
      const point = this.remotePoint(touch.x, touch.y);
      if (phase === 'up') {
        this.remoteContacts.delete(touch.id);
        if (this.remoteContacts.size === 0) {
          this.typingTarget = point;
        }
      } else {
        if (phase === 'down') {
          this.cancelDictation();
        }
        this.remoteContacts.set(touch.id, { id: id, x: point.x, y: point.y });
      }
      events.push({ type: 'touch', id: id, phase: phase, x: point.x, y: point.y });
    }
    if (events.length > 0) {
      this.send(events);
    }
  }

  private onTouchPanel(event: TouchEvent): void {
    if (!this.acceptsCanvasGesture()) {
      return;
    }
    if (event.type === TouchType.Cancel) {
      this.cancelGesture(true);
      return;
    }
    const touches = event.type === TouchType.Up ?
      event.touches.filter((touch: TouchObject) => !event.changedTouches.some((up: TouchObject) => up.id === touch.id)) :
      event.touches;
    const count = touches.length;
    if (count === 0) {
      this.finishTouch();
      return;
    }
    const touch = touches[0];
    if (this.maxFingers === 0) {
      if (event.type !== TouchType.Down) {
        return;
      }
      this.startGesture(touch);
    }
    this.maxFingers = Math.max(this.maxFingers, count);
    if (count < this.previousCount || count > 2) {
      this.reduceFingers = true;
    }
    if (this.reduceFingers) {
      this.releaseButton();
      this.previousCount = count;
      return;
    }
    if (count === 1 && touch.id !== this.primaryId) {
      return;
    }
    const x = count === 2 ? (touch.x + touches[1].x) / 2 : touch.x;
    const y = count === 2 ? (touch.y + touches[1].y) / 2 : touch.y;
    const span = count === 2 ? Math.max(1, Math.hypot(touches[1].x - touch.x, touches[1].y - touch.y)) : 0;
    if (count !== this.previousCount) {
      if (count === 2) {
        this.fingerSpan = span;
        this.clearDragTimer();
        if (this.buttonHeld) {
          this.gestureMoved = true;
          this.releaseButton();
        }
      }
      this.previousCount = count;
      this.lastX = x;
      this.lastY = y;
      this.firstX = x;
      this.firstY = y;
    } else if (event.type === TouchType.Move && count === 2) {
      this.moveTwoFingers(x, y, span);
    } else if (event.type === TouchType.Move) {
      const threshold = 3.5;
      if (!this.gestureMoved && Math.hypot(x - this.firstX, y - this.firstY) >= threshold) {
        this.gestureMoved = true;
        this.clearDragTimer();
      }
      if (this.gestureMoved || this.buttonHeld) {
        this.movePointer(x - this.lastX, y - this.lastY);
        this.lastX = x;
        this.lastY = y;
      }
    }
  }

  @Builder
  private Icon($$: IconOptions) {
    // Path coordinates are pixels. The viewport scales them to the component size in vp.
    Shape() {
      Path({ commands: $$.icon }).fill(Color.Transparent).stroke($$.tint).strokeWidth('1.9px')
        .strokeLineCap(LineCapStyle.Round).strokeLineJoin(LineJoinStyle.Round);
    }.viewPort({ x: 0, y: 0, width: '24px', height: '24px' }).width($$.size ?? 22).height($$.size ?? 22)
      .accessibilityLevel('no-hide-descendants').hitTestBehavior(HitTestMode.None);
  }

  @Builder
  private IconLabel($$: IconLabelOptions) {
    Row({ space: 5 }) {
      this.Icon({ icon: $$.icon, tint: $$.tint, size: 16 });
      Text($$.label).fontSize($$.fontSize ?? 13).fontColor($$.tint).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis });
    }
  }

  @Builder
  private BackControl(label: string, action: () => void) {
    Button({ type: ButtonType.Normal }) {
      this.Icon({ icon: ActionIcon.Back, tint: INK });
    }.width(44).height(44).padding(0).borderRadius(10).backgroundColor(PANEL)
      .accessibilityText(label).onClick(action);
  }

  @Builder
  private BrandBar() {
    Row({ space: 8 }) {
      if (this.codePageOpen) {
        this.BackControl('返回设备', () => this.closeCodePage());
      }
      Image($r('app.media.app_icon')).width(30).height(30).borderRadius(8).accessibilityLevel('no');
      Text('Airhand').fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1);
      if (this.handle === 0 && this.relay === 'disconnected') {
        Button({ type: ButtonType.Normal }) {
          this.IconLabel({ icon: ActionIcon.Refresh, label: '重试中继', tint: INK });
        }.height(44).padding({ left: 8, right: 8 }).backgroundColor(FIELD).borderRadius(10)
          .accessibilityText('重试中继').onClick(() => this.start());
      } else {
        Row({ space: 6 }) {
          Column().width(6).height(6).borderRadius(3).backgroundColor(this.relay === 'connected' ? ACCENT : WAITING);
          Text(this.relay === 'connected' ? '中继已连接' : this.relay === 'connecting' ? '正在连接中继' : '中继正在重连')
            .fontColor(MUTED).fontSize(12);
        }.height(32).padding({ left: 10, right: 10 }).backgroundColor(PANEL).borderRadius(16);
      }
      Button({ type: ButtonType.Normal }) {
        this.IconLabel({ icon: ActionIcon.Settings, label: '中继设置', tint: INK });
      }.id('airhand_relay_settings').height(44).padding({ left: 8, right: 8 })
        .backgroundColor(FIELD).borderRadius(10).accessibilityText('中继设置').onClick(() => this.openRelaySettings());
    }.width('100%').height(52).padding({ left: 16, right: 16 });
  }

  @Builder
  private DeviceCard(device: SavedDevice, featured: boolean) {
    Column() {
      if (featured) {
        Stack() {
          Column({ space: 6 }) {
            Stack({ alignContent: Alignment.TopStart }) {
              Row({ space: 6 }) {
                Column({ space: 6 }) {
                  Column().width('100%').height(5).borderRadius(2).backgroundColor('#52786A');
                  Column().width('76%').height(4).borderRadius(2).backgroundColor('#38584B');
                  Column().width('90%').height(4).borderRadius(2).backgroundColor('#38584B');
                }.alignItems(HorizontalAlign.Start).layoutWeight(1);
                Column().width(29).height(28).borderRadius(4).backgroundColor('#2B473B');
              }.width('100%').height('100%').padding(11);
            }.width(112).height(68).border({ width: 2, color: '#649A84' }).borderRadius(8).backgroundColor(CANVAS);
            Column().width(42).height(3).borderRadius(2).backgroundColor('#649A84');
          }
        }.width('100%').height(this.availableHeight() < 480 ? 100 : 130)
          .linearGradient({ angle: 120, colors: [['#243D33', 0], [CANVAS, 1]] })
          .accessibilityLevel('no-hide-descendants');
      }
      Row({ space: 10 }) {
        if (!featured) {
          Stack() {
            this.Icon({ icon: ActionIcon.Monitor, tint: ACCENT });
          }.width(44).height(44).borderRadius(9).backgroundColor(FIELD);
        }
        Column({ space: 4 }) {
          Text(device.name).fontColor(INK).fontSize(16).fontWeight(FontWeight.Medium).width('100%')
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis });
          Row({ space: 5 }) {
            Column().width(6).height(6).borderRadius(3).backgroundColor(
              device.code === this.activeCode && this.phase === 'live' ? ACCENT :
                (this.onlineCodes.includes(device.code) ? ACCENT : MUTED));
            Text((device.code === this.activeCode && this.phase === 'live' ? '当前会话' : this.presence(device.code)) +
              (device.directTouch ? ' · 直触' : ' · 触控板')).fontColor(MUTED).fontSize(12).maxLines(1);
          }.width('100%');
        }.alignItems(HorizontalAlign.Start).layoutWeight(1);
        if (this.manageDevices) {
          Button({ type: ButtonType.Normal }) {
            this.IconLabel({ icon: ActionIcon.Remove, label: this.forgetCode === device.code ? '确认移除' : '移除',
              tint: ERROR });
          }.height(44).padding({ left: 9, right: 9 }).backgroundColor(FIELD).borderRadius(9)
            .accessibilityText(this.forgetCode === device.code ? '确认移除' : '移除')
            .enabled(this.phase !== 'live' || this.activeCode !== device.code)
            .onClick(() => this.forgetDevice(device.code));
        } else {
          Button({ type: ButtonType.Normal }) {
            this.IconLabel({ icon: ActionIcon.Connect,
              label: device.code === this.activeCode && this.phase === 'live' ? '返回会话' : '连接',
              tint: featured ? ACCENT_INK : ACCENT, fontSize: 14 });
          }.height(44).padding({ left: 10, right: 10 }).borderRadius(9).backgroundColor(featured ? ACCENT : FIELD)
            .accessibilityText(device.code === this.activeCode && this.phase === 'live' ? '返回会话' : `连接 ${device.name}`)
            .enabled((this.phase === 'idle' || this.phase === 'live') &&
              (this.relay === 'connected' || (device.code === this.activeCode && this.phase === 'live')))
            .onClick(() => this.chooseDevice(device));
        }
      }.width('100%').padding(12);
    }.width('100%').backgroundColor(PANEL).border({ width: 1, color: BORDER }).borderRadius(featured ? 16 : 12).clip(true);
  }

  @Builder
  private DeviceList() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text('已配对设备').fontColor(INK).fontSize(28).fontWeight(FontWeight.Bold).layoutWeight(1);
        if (this.devices.length > 0) {
          Button({ type: ButtonType.Normal }) {
            this.IconLabel({ icon: this.manageDevices ? ActionIcon.Check : ActionIcon.Manage,
              label: this.manageDevices ? '完成' : '管理', tint: this.manageDevices ? ACCENT : MUTED, fontSize: 14 });
          }.height(44).padding({ left: 8, right: 8 }).backgroundColor(BG).borderRadius(8)
            .accessibilityText(this.manageDevices ? '完成' : '管理')
            .onClick(() => { this.manageDevices = !this.manageDevices; this.forgetCode = ''; });
        }
      }.width('100%');
      if (this.devices.length === 0) {
        Column({ space: 12 }) {
          this.Icon({ icon: ActionIcon.Monitor, tint: ACCENT, size: 24 });
          Text('暂无已配对设备').fontSize(16).fontColor(MUTED);
        }.width('100%').padding(24).backgroundColor(PANEL).border({ width: 1, color: BORDER }).borderRadius(16);
      }
      ForEach(this.devices, (device: SavedDevice, index: number) => {
        this.DeviceCard(device, index === 0 && !this.manageDevices);
      }, (device: SavedDevice, index: number) =>
        `${device.code}:${device.directTouch}:${device.name}:${index}:${this.presence(device.code)}`);
      if (this.storageProblem) {
        Text(this.storageProblem).fontColor(ERROR).fontSize(13).width('100%');
      }
    }.width('100%');
  }

  @Builder
  private CodeInput() {
    Stack() {
      Row({ space: 6 }) {
        ForEach(CODE_SLOTS, (slot: number) => {
          Text(this.code.charAt(slot) || '·').fontSize(22).fontWeight(FontWeight.Medium).fontFamily('monospace')
            .fontColor(this.code.charAt(slot) ? INK : MUTED).textAlign(TextAlign.Center).height(52).layoutWeight(1)
            .backgroundColor(FIELD).borderRadius(8).border({ width: 1,
              color: this.problem ? ERROR : this.codeEditing && slot === Math.min(5, this.codeCaret) ? ACCENT : BORDER });
        }, (slot: number) => `${slot}`);
      }.width('100%').accessibilityLevel('no-hide-descendants').hitTestBehavior(HitTestMode.None);
      TextInput({ text: this.code, controller: this.codeController })
        .id('airhand_code').accessibilityText('六位控制码').type(InputType.Number).maxLength(6)
        .fontColor(Color.Transparent).caretColor(Color.Transparent).selectedBackgroundColor(Color.Transparent)
        .backgroundColor(Color.Transparent).height(52).width('100%').enterKeyType(EnterKeyType.Go)
        .enabled(this.phase === 'idle' || this.phase === 'live')
        .onAreaChange(() => this.focusCode())
        .onEditChange((editing: boolean) => { this.codeEditing = editing; })
        .onTextSelectionChange((_start: number, end: number) => { this.codeCaret = end; })
        .onChange((value: string) => this.onCodeChanged(value))
        .onSubmit(() => { if (this.canConnectByCode()) { this.requestConnection(this.code); } });
    }.width('100%');
  }

  @Builder
  private ConnectByCode(inline: boolean) {
    Column({ space: 12 }) {
      if (inline) {
        Row({ space: 8 }) {
          Text('连接设备').fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1);
          Button({ type: ButtonType.Normal }) {
            this.Icon({ icon: ActionIcon.ExpandPage, tint: INK });
          }.width(44).height(44).padding(0).borderRadius(8).backgroundColor(FIELD)
            .accessibilityText('打开连接页').onClick(() => {
              this.codeFocusPending = this.codeEditing;
              this.codePageOpen = true;
            });
        }.width('100%');
      }
      Text('六位控制码').fontSize(14).fontWeight(FontWeight.Medium).fontColor(INK).width('100%');
      this.CodeInput();
      if (this.pairingFor && this.pairingFor === this.code) {
        Text('配对码').fontSize(14).fontColor(INK).width('100%');
        TextInput({ placeholder: '对方设备显示的六位配对码', text: this.pairing, controller: this.pairingController })
          .accessibilityText('六位配对码').type(InputType.NUMBER_PASSWORD).maxLength(6).fontSize(18)
          .fontColor(INK).placeholderColor(MUTED).enterKeyType(EnterKeyType.Go)
          .backgroundColor(FIELD).borderRadius(10).height(48).width('100%').enabled(this.phase === 'idle')
          .onChange((value: string) => { this.pairing = value.replace(/[^0-9]/g, '').slice(0, 6); })
          .onSubmit(() => { if (this.canConnectByCode()) { this.requestConnection(this.code); } });
      }
      if (this.problem) {
        Text(this.problem).fontColor(ERROR).fontSize(14).width('100%');
      }
      if (this.changedHostCode && this.changedHostCode === this.code) {
        Button(this.confirmIdentity ? '确认移除旧的设备身份' : '更换已保存的设备身份', { type: ButtonType.Normal })
          .width('100%').height(44).borderRadius(10).backgroundColor(FIELD).fontColor(ERROR)
          .onClick(() => this.replaceIdentity());
      }
      if (this.phase === 'idle' || this.phase === 'live') {
        Row({ space: 8 }) {
          Checkbox({ name: '记住这台设备' }).select(this.rememberDevice).selectedColor(ACCENT)
            .shape(CheckBoxShape.ROUNDED_SQUARE).mark({ strokeColor: ACCENT_INK, size: 13, strokeWidth: 2 })
            .width(22).height(22).margin({ left: 11, right: 11 })
            .responseRegion({ x: -11, y: -11, width: 44, height: 44 }).accessibilityText('记住这台设备')
            .onChange((checked: boolean) => { this.rememberDevice = checked; });
          Text('记住这台设备').fontColor(MUTED).fontSize(14).layoutWeight(1).height(44)
            .onClick(() => { this.rememberDevice = !this.rememberDevice; });
        }.width('100%').height(44);
        Button({ type: ButtonType.Normal }) {
          this.IconLabel({ icon: ActionIcon.Connect,
            label: this.pairingFor === this.code && this.code.length === 6 ? '配对并连接' : '连接设备',
            tint: ACCENT_INK, fontSize: 16 });
        }.width('100%').height(48).borderRadius(10).backgroundColor(ACCENT).enabled(this.canConnectByCode())
          .accessibilityText(this.pairingFor === this.code && this.code.length === 6 ? '配对并连接' : '连接设备')
          .onClick(() => this.requestConnection(this.code));
      } else {
        Text(this.phase === 'waiting' ? '等待设备上线' : this.phase === 'reconnecting' ? '正在重新连接' : '正在连接设备')
          .fontSize(14).fontColor(WAITING).width('100%');
        Button('取消连接', { type: ButtonType.Normal }).width('100%').height(44).borderRadius(10)
          .backgroundColor(FIELD).fontColor(INK).onClick(() => this.closeSession());
      }
    }.width('100%').padding(16).backgroundColor(PANEL).border({ width: 1, color: BORDER }).borderRadius(16);
  }

  @Builder
  private RelaySettingsPanel() {
    Column() {
      Row({ space: 8 }) {
        if (this.relayConfig) {
          this.BackControl('返回设备', () => this.closeRelaySettings());
        }
        Text('中继设置').fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1);
      }.width('100%').height(52).padding({ left: 16, right: 16 });
      Scroll() {
        Column({ space: 12 }) {
          Text('服务器地址').fontSize(15).fontColor(INK).width('100%');
          TextInput({ text: this.relayAddress, placeholder: 'relay.example.com:4433' })
            .id('airhand_relay_address').accessibilityText('服务器地址').type(InputType.URL)
            .height(48).width('100%').fontSize(16).fontColor(INK).placeholderColor(MUTED)
            .backgroundColor(FIELD).borderRadius(10).maxLength(260).enabled(!this.checkingRelay)
            .onChange((value: string) => { this.relayAddress = value; this.relaySettingsProblem = ''; });
          Text('证书指纹').fontSize(15).fontColor(INK).width('100%');
          TextInput({ text: this.relayFingerprint, placeholder: '64 位 SHA-256 指纹' })
            .id('airhand_relay_fingerprint').accessibilityText('证书指纹').type(InputType.URL)
            .height(48).width('100%').fontSize(15).fontColor(INK).placeholderColor(MUTED)
            .backgroundColor(FIELD).borderRadius(10).maxLength(200).enabled(!this.checkingRelay)
            .onChange((value: string) => { this.relayFingerprint = value; this.relaySettingsProblem = ''; });
          Text('从中继启动日志复制证书指纹。被控电脑须连接同一台中继。')
            .width('100%').fontSize(14).fontColor(MUTED);
          if (!this.relayConfig && this.canImportLegacyDevices) {
            Row({ space: 6 }) {
              Checkbox({ name: '沿用旧版配对' }).id('airhand_relay_import_legacy')
                .select(this.importLegacyDevices).selectedColor(ACCENT).enabled(!this.checkingRelay)
                .accessibilityText('沿用旧版配对').width(24).height(24)
                .responseRegion({ x: -10, y: -10, width: 44, height: 44 })
                .onChange((checked: boolean) => { this.importLegacyDevices = checked; });
              Text('沿用旧版配对（填写原中继时选择）').fontSize(14).fontColor(INK).layoutWeight(1)
                .height(44).onClick(() => {
                  if (!this.checkingRelay) {
                    this.importLegacyDevices = !this.importLegacyDevices;
                  }
                });
            }.width('100%');
          }
          if (this.phase === 'live') {
            Text('连接新中继后，当前远控会话会断开。').width('100%').fontSize(14).fontColor(WAITING);
          }
          if (this.relaySettingsProblem || this.storageProblem) {
            Text(this.relaySettingsProblem || this.storageProblem).width('100%').fontSize(14).fontColor(ERROR);
          }
          Button(this.checkingRelay ? '正在验证中继' : '连接并保存', { type: ButtonType.Normal })
            .id('airhand_relay_save').width('100%').height(48).borderRadius(10).backgroundColor(ACCENT)
            .fontSize(16).fontColor(ACCENT_INK).enabled(!this.checkingRelay && this.store !== undefined)
            .onClick(() => this.checkRelaySettings());
          if (this.checkingRelay) {
            Button('取消验证', { type: ButtonType.Normal }).width('100%').height(44)
              .borderRadius(10).backgroundColor(FIELD).fontColor(INK).onClick(() => this.stopRelayCheck());
          }
        }.width('100%').constraintSize({ maxWidth: 520 }).padding(16)
          .backgroundColor(PANEL).borderRadius(16).border({ width: 1, color: BORDER });
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
        .padding({ left: 16, right: 16, top: 12, bottom: 16 });
    }.width('100%').height('100%');
  }

  @Builder
  private ConnectionPanel() {
    Column() {
      this.BrandBar();
      Scroll() {
        Column({ space: 12 }) {
          if (this.relayProblem) {
            Text(this.relayProblem).fontColor(ERROR).fontSize(14).width('100%');
          }
          if (this.hostShare && this.relayConfig && !this.codePageOpen && !this.shareStatus.request &&
            this.shareStatus.phase !== 'authorizing' && this.shareStatus.phase !== 'sharing') {
            HostSharePanel({ status: this.shareStatus, onRotateCode: () => { this.hostShare?.refreshPairingCode(); },
              onRetry: () => { this.listenForShareRequests(); } });
          }
          if (this.devicesOpen && this.phase === 'live' && !this.codePageOpen) {
            Button({ type: ButtonType.Normal }) {
              this.IconLabel({ icon: ActionIcon.Connect, label: `返回 ${this.hostName} 的会话`, tint: ACCENT, fontSize: 14 });
            }.width('100%').height(44).padding({ left: 10, right: 10 }).backgroundColor(PANEL).borderRadius(10)
              .accessibilityText(`返回 ${this.hostName} 的会话`)
              .onClick(() => this.returnToSession());
          }
          if (this.codePageOpen || (!this.hasDeviceColumns() && this.phase !== 'idle' && this.phase !== 'live')) {
            Column({ space: 12 }) {
              Text('连接设备').fontSize(28).fontWeight(FontWeight.Bold).fontColor(INK).width('100%');
              this.ConnectByCode(false);
            }.width('100%').constraintSize({ maxWidth: 460 });
          } else if (this.hasDeviceColumns()) {
            Row({ space: 14 }) {
              Column() { this.DeviceList(); }.layoutWeight(1);
              Column() { this.ConnectByCode(true); }.layoutWeight(1);
            }.width('100%').alignItems(VerticalAlign.Top);
          } else {
            this.DeviceList();
          }
        }.width('100%').constraintSize({ maxWidth: 920 }).padding({ top: 12, bottom: 16, left: 16, right: 16 });
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto);
      if (!this.codePageOpen && !this.hasDeviceColumns() && (this.phase === 'idle' || this.phase === 'live')) {
        Column() {
          Button({ type: ButtonType.Normal }) {
            this.IconLabel({ icon: ActionIcon.Code, label: '使用六位码', tint: ACCENT, fontSize: 16 });
          }.width('100%').height(48).backgroundColor(PANEL).border({ width: 1, color: BORDER }).borderRadius(12)
            .accessibilityText('使用六位码')
            .onClick(() => { this.codePageOpen = true; });
        }.width('100%').padding({ left: 16, right: 16, top: 4, bottom: 12 });
      }
    }.width('100%').height('100%');
  }


  @Builder
  private DisplayChoices() {
    Column({ space: 6 }) {
      if (this.displays.length > 0) {
        Text('显示器').fontColor(MUTED).fontSize(13).width('100%');
        ForEach(this.displays, (screen: RemoteDisplay) => {
          Button(`${screen.name || ('显示器 ' + (screen.index + 1))}  ${screen.width}×${screen.height}${screen.index === this.currentDisplay ? ' · 当前' : ''}`,
            { type: ButtonType.Normal })
            .width('100%').height(44).borderRadius(8).fontSize(13)
            .backgroundColor(FIELD).fontColor(screen.index === this.currentDisplay ? ACCENT : INK)
            .enabled(this.pendingDisplay < 0 && screen.index !== this.currentDisplay)
            .onClick(() => this.changeDisplay(screen));
        }, (screen: RemoteDisplay) => `${screen.index}`);
      }
    }.width('100%');
  }

  @Builder
  private QualityChoices() {
    Column({ space: 6 }) {
      Text(`画质 · ${this.selectedPreset().title}`).fontColor(MUTED).fontSize(13).width('100%');
      Row({ space: 6 }) {
        ForEach(VIDEO_PRESETS, (preset: VideoPreset) => {
          Button(preset.title, { type: ButtonType.Normal }).height(44).layoutWeight(1).borderRadius(8)
            .fontSize(13).backgroundColor(FIELD).fontColor(this.videoPreset === preset.id ? ACCENT : INK)
            .enabled(!this.qualityPending && this.videoPreset !== preset.id)
            .onClick(() => this.changePreset(preset));
        }, (preset: VideoPreset) => preset.id);
      }.width('100%');
      Row({ space: 6 }) {
        ForEach(RESOLUTION_CHOICES, (choice: ResolutionChoice) => {
            Button(choice.title, { type: ButtonType.Normal }).height(40).layoutWeight(1).borderRadius(8)
              .fontSize(13).backgroundColor(FIELD).fontColor(this.resolutionMode === choice.id ? ACCENT : INK)
              .enabled(this.resolutionMode !== choice.id)
              .accessibilityText(choice.id === 'auto' ? '传输分辨率适应屏幕' : '传输分辨率原画')
              .onClick(() => this.setResolutionMode(choice.id));
          }, (choice: ResolutionChoice) => choice.id);
      }.width('100%');
      if (this.videoWidth > 0 && this.videoHeight > 0) {
        Text(`当前画面 ${this.videoWidth}×${this.videoHeight}` +
          (this.resolutionMode === 'auto' ? ` · 屏幕短边 ${this.fitShort()} px` : ' · 原画不限'))
          .fontColor(MUTED).fontSize(12).width('100%');
      }
    }.width('100%');
  }

  @Builder
  private ClipboardBody() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text(this.viewOnly ? '仅观看' : '发送手机剪贴板文字').fontColor(INK).fontSize(14).layoutWeight(1);
        if (this.clipboardPending) {
          Text('发送中…').fontColor(MUTED).fontSize(13);
        } else if (!this.viewOnly) {
          PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
            .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) {
                this.sendClipboard();
              } else {
                this.clipboardStatus = '系统未授予本次粘贴权限';
              }
            });
        }
      }.width('100%');
      Row({ space: 8 }) {
        Text(this.clipboardText ? '电脑有文字可复制' : '等待电脑复制文字')
          .fontColor(MUTED).fontSize(14).layoutWeight(1);
        Button({ type: ButtonType.Normal }) {
          this.IconLabel({ icon: ActionIcon.Copy, label: '复制到手机', tint: ACCENT });
        }.height(44).padding({ left: 9, right: 9 }).borderRadius(8).backgroundColor(FIELD)
          .accessibilityText('复制到手机').enabled(!!this.clipboardText).onClick(() => this.copyRemoteClipboard());
      }.width('100%');
      if (this.clipboardStatus) {
        Text(this.clipboardStatus).fontColor(MUTED).fontSize(13).width('100%');
      }
    }.width('100%');
  }

  @Builder
  private SheetButton($$: SheetButtonOptions) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 10 }) {
        this.Icon({ icon: $$.icon, tint: $$.danger ? ERROR : $$.selected ? ACCENT : INK, size: 21 });
        Text($$.label).fontSize(16).fontColor($$.danger ? ERROR : INK).layoutWeight(1);
        if ($$.value) {
          Text($$.value).fontSize(13).fontColor($$.selected ? ACCENT : MUTED).maxLines(1);
        }
        if ($$.opensSheet) {
          this.Icon({ icon: ActionIcon.ChevronRight, tint: $$.danger ? ERROR : MUTED, size: 14 });
        }
      }.width('100%');
    }.width('100%').height(48).padding({ left: 12, right: 12 }).borderRadius(9).backgroundColor(FIELD)
      .enabled($$.enabled ?? true).accessibilityText($$.value ? `${$$.label}，${$$.value}` : $$.label).onClick($$.action);
  }

  @Builder
  private MoreTools() {
    Column({ space: 6 }) {
      this.SheetButton({ label: '操控方式', icon: this.direct ? ActionIcon.Touch : ActionIcon.Trackpad,
        value: this.direct ? '直触' : '触控板', enabled: !this.qualityPending,
        action: () => { this.switchControlMode(); } });
      this.SheetButton({ label: this.viewOnly ? '恢复操控' : '仅观看',
        icon: this.viewOnly ? ActionIcon.Control : ActionIcon.Eye, selected: this.viewOnly,
        action: () => this.toggleViewOnly() });
      this.SheetButton({ label: '画质', icon: ActionIcon.Quality, value: this.selectedPreset().title, opensSheet: true,
        action: () => this.showSessionSheet('quality') });
      this.SheetButton({ label: this.wide ? '切换竖屏' : '切换横屏',
        icon: this.wide ? ActionIcon.RotatePortrait : ActionIcon.RotateLandscape, action: () => {
          this.dismissSessionSheet();
          this.rotateSession();
        } });
      this.SheetButton({ label: '声音', icon: this.soundEnabled ? ActionIcon.Volume : ActionIcon.Muted,
        value: this.soundEnabled ? '已开启' : '已静音', selected: this.soundEnabled, action: () => this.toggleSound() });
      this.SheetButton({ label: '剪贴板', icon: ActionIcon.Clipboard, value: this.clipboardText ? '有文字' : '',
        selected: !!this.clipboardText, opensSheet: true, action: () => this.showSessionSheet('clipboard') });
      this.SheetButton({ label: '右键', icon: ActionIcon.RightClick, enabled: this.canSendRemoteInput(), action: () => {
        this.dismissSessionSheet();
        this.click('right');
      } });
      if (this.wide) {
        this.SheetButton({ label: '工具栏位置', icon: this.leftHanded ? ActionIcon.ToolbarLeft : ActionIcon.ToolbarRight,
          value: this.leftHanded ? '左侧' : '右侧', action: () => this.switchToolbarSide() });
      }
      this.SheetButton({ label: '断开连接', icon: ActionIcon.Disconnect, danger: true, opensSheet: true,
        action: () => this.showSessionSheet('disconnect') });
      if (this.pictureProblem) {
        Text(this.pictureProblem).fontColor(ERROR).fontSize(13).width('100%');
      }
    }.width('100%');
  }


  private sheetTitle(): string {
    switch (this.sessionSheet) {
      case 'display': return '选择显示器';
      case 'quality': return '画质';
      case 'clipboard': return '文字剪贴板';
      case 'status': return '连接状态';
      case 'disconnect': return '断开连接';
      case 'switch': return '切换远程电脑';
      default: return '更多工具';
    }
  }

  @Builder
  private SessionSheetBody() {
    if (this.sessionSheet === 'display') {
      if (this.displays.length > 0) {
        this.DisplayChoices();
      } else {
        Text('正在读取电脑的显示器').fontColor(MUTED).fontSize(14).width('100%');
      }
    } else if (this.sessionSheet === 'quality') {
      this.QualityChoices();
    } else if (this.sessionSheet === 'clipboard') {
      this.ClipboardBody();
    } else if (this.sessionSheet === 'status') {
      Text(this.stats || '正在接收画面').fontColor(ACCENT).fontSize(17).width('100%');
      if (this.videoWidth > 0 && this.videoHeight > 0) {
        Text(`画面 ${this.videoWidth} × ${this.videoHeight}`).fontColor(MUTED).fontSize(14).width('100%');
      }
      if (this.safety) {
        Text(`安全校验码 ${this.safety}`).fontColor(MUTED).fontSize(14).width('100%');
      }
    } else if (this.sessionSheet === 'disconnect' || this.sessionSheet === 'switch') {
      Text(this.sessionSheet === 'switch' ? '连接另一台电脑会结束当前会话。' : '断开后可以从设备页重新连接。')
        .fontColor(MUTED).fontSize(16).width('100%');
      Row({ space: 8 }) {
        Button('继续会话', { type: ButtonType.Normal }).height(44).layoutWeight(1).borderRadius(9)
          .fontSize(14).backgroundColor(FIELD).fontColor(INK).onClick(() => {
            this.dismissSessionSheet();
            this.returnToSession();
          });
        Button(this.sessionSheet === 'switch' ? '确认切换' : '确认断开', { type: ButtonType.Normal })
          .height(44).layoutWeight(1).fontSize(14).borderRadius(9).backgroundColor(ERROR).fontColor(BG)
          .onClick(() => {
            if (this.sessionSheet === 'switch') {
              this.confirmDeviceSwitch();
            } else {
              this.closeSession();
            }
          });
      }.width('100%');
    } else {
      this.MoreTools();
    }
    if ((this.sessionSheet === 'display' || this.sessionSheet === 'quality') &&
      (this.pendingDisplay >= 0 || this.qualityPending || this.pictureProblem)) {
      Text(this.pictureProblem || (this.pendingDisplay >= 0 ? '正在切换显示器…' : '正在应用画质…'))
        .fontColor(this.pictureProblem ? ERROR : WAITING).fontSize(13).width('100%');
    }
  }

  @Builder
  private SessionOverlay() {
    Stack({ alignContent: this.useSideToolbar() ? (this.leftHanded ? Alignment.Start : Alignment.End) : Alignment.Bottom }) {
      Column() {
      }.width('100%').height('100%').backgroundColor('#99090D0B').accessibilityLevel('no')
        .hitTestBehavior(HitTestMode.Block).onClick(() => this.dismissSessionSheet());
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Text(this.sheetTitle()).fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1);
          Button({ type: ButtonType.Normal }) {
            Stack({ alignContent: Alignment.Center }) {
              this.Icon({ icon: ActionIcon.Close, tint: INK, size: 20 });
            }.width(32).height(32).borderRadius(16).backgroundColor(FIELD)
              .border({ width: 1, color: BORDER });
          }.width(44).height(44).padding(0).backgroundColor(Color.Transparent)
            .id('airhand_close_sheet').accessibilityText('关闭').onClick(() => this.dismissSessionSheet());
        }.width('100%');
        Scroll() {
          Column({ space: 8 }) {
            this.SessionSheetBody();
          }.width('100%');
        }.width('100%').scrollBar(BarState.Auto).constraintSize({
          maxHeight: Math.max(100, this.contentHeight * 0.82 - 76)
        });
      }.width(this.useSideToolbar() ? 360 : '100%').constraintSize({ maxWidth: 460 })
        .padding(14).borderRadius(16).border({ width: 1, color: BORDER }).backgroundColor(PANEL);
    }.width('100%').height('100%');
  }

  @Builder
  private ToolButton($$: ToolButtonOptions) {
    Button({ type: ButtonType.Normal }) {
      Flex({ direction: this.useSideToolbar() || this.availableHeight() >= 400 ? FlexDirection.Column : FlexDirection.Row,
        justifyContent: FlexAlign.Center, alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(this.useSideToolbar() || this.availableHeight() >= 400 ? 2 : 4) } }) {
        this.Icon({ icon: $$.icon, tint: $$.selected ? ACCENT : INK });
        Text($$.label).fontSize(12).fontColor($$.selected ? ACCENT : INK).maxLines(1);
      }
    }.height(this.useSideToolbar() || this.availableHeight() >= 400 ? 52 : 44)
      .width(this.useSideToolbar() ? '100%' : 'auto').layoutWeight(this.useSideToolbar() ? 0 : 1)
      .margin(3).padding(2).borderRadius(10).backgroundColor($$.selected ? ACTIVE_CONTROL : FIELD).enabled($$.enabled ?? true)
      .accessibilityText($$.label).focusOnTouch(false).onClick($$.action);
  }

  @Builder
  private VoiceButton() {
    Button({ type: ButtonType.Normal }) {
      this.Icon({ icon: ActionIcon.Microphone, tint: this.voiceRecording ? ACCENT : MUTED });
    }.id('airhand_voice_hold').height(this.useSideToolbar() || this.availableHeight() >= 400 ? 52 : 44)
      .width(this.useSideToolbar() ? '100%' : 'auto').layoutWeight(this.useSideToolbar() ? 0 : 1)
      .margin(3).padding(2).borderRadius(10).backgroundColor(this.voiceRecording ? ACTIVE_CONTROL : FIELD)
      .enabled(this.keyboardAvailable())
      .accessibilityText('按住说话').focusOnTouch(false)
      .gesture(LongPressGesture({ fingers: 1, repeat: false, duration: 300 })
        .onAction(() => this.startDictation()).onActionEnd(() => this.finishDictation())
        .onActionCancel(() => this.cancelDictation()));
  }

  @Builder
  private SessionActions() {
    Flex({ direction: this.useSideToolbar() ? FlexDirection.Column : FlexDirection.Row,
      justifyContent: FlexAlign.Center, alignItems: ItemAlign.Center }) {
      this.ToolButton({
        label: this.zoom > 1 ? '全图' : '放大',
        icon: this.zoom > 1 ? ActionIcon.FitScreen : ActionIcon.ZoomIn,
        selected: this.zoom > 1, enabled: this.hasFrames, action: () => this.toggleZoom(),
      });
      this.ToolButton({
        label: this.keyboardOpen ? '收起' : '键盘',
        icon: this.keyboardOpen ? ActionIcon.HideKeyboard : ActionIcon.Keyboard,
        selected: this.keyboardOpen, enabled: this.keyboardOpen || this.keyboardAvailable(),
        action: () => this.toggleKeyboard(),
      });
      this.VoiceButton();
      this.ToolButton({
        label: '显示', icon: ActionIcon.Monitor,
        selected: this.sessionSheet === 'display', action: () => this.showSessionSheet('display'),
      });
      this.ToolButton({
        label: '更多', icon: ActionIcon.More, selected: this.sessionSheet === 'more' || !!this.clipboardText,
        action: () => this.showSessionSheet('more'),
      });
    }.width(this.useSideToolbar() ? 64 : '100%').height(this.useSideToolbar() ? '100%' : 'auto')
      .padding(3).borderRadius(12).backgroundColor(PANEL);
  }

  private miniMapDesktop(): DesktopFrame {
    const aspect = this.pictureWidth() / this.pictureHeight();
    return desktopFrame(MAP_WIDTH, MAP_HEIGHT, Math.min(MAP_WIDTH - 8, (MAP_HEIGHT - 8) * aspect),
      Math.min(MAP_HEIGHT - 8, (MAP_WIDTH - 8) / aspect), 1, 0, 0);
  }

  @Builder
  private ViewportMiniMap() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
      }.width(this.miniMapDesktop().width).height(this.miniMapDesktop().height).borderRadius(4)
        .backgroundColor(CANVAS).border({ color: BORDER, width: 1 })
        .position({ x: this.miniMapDesktop().left, y: this.miniMapDesktop().top }).hitTestBehavior(HitTestMode.None);
      Column() {
      }.width(this.mapView().width * this.miniMapDesktop().width)
        .height(this.mapView().height * this.miniMapDesktop().height)
        .backgroundColor('#4488EDBD').border({ color: ACCENT, width: 1 }).borderRadius(3)
        .position({ x: this.miniMapDesktop().left + this.mapView().left * this.miniMapDesktop().width,
          y: this.miniMapDesktop().top + this.mapView().top * this.miniMapDesktop().height })
        .hitTestBehavior(HitTestMode.None);
    }.width(MAP_WIDTH).height(MAP_HEIGHT).clip(true).borderRadius(8).backgroundColor(PANEL)
      .id('airhand_minimap').border({ color: BORDER, width: 1 })
      .accessibilityText('位置小地图，点击或用方向键移动视区')
      .position(this.mapPosition() ?? { x: 0, y: 0 }).focusable(true).hitTestBehavior(HitTestMode.Block)
      .onKeyEvent((event: KeyEvent) => this.moveMiniMap(event))
      .onClick((event: ClickEvent) => this.navigateMiniMap(event));
  }

  @Builder
  private DesktopTouchPanel() {
    Stack() {
    }.width('100%').height('100%').id('airhand_direct_surface').hitTestBehavior(HitTestMode.Block)
      .gesture(GestureGroup(GestureMode.Exclusive,
        PinchGesture({ fingers: 2, distance: 5, isFingerCountLimited: true })
          .onActionStart((event: GestureEvent) => this.startDesktopPinch(event))
          .onActionUpdate((event: GestureEvent) => this.moveDesktopPinch(event))
          .onActionEnd(() => { this.directPinchScale = 0; })
          .onActionCancel(() => { this.directPinchScale = 0; }),
        PanGesture({ fingers: 2, distance: 8, isFingerCountLimited: true })
          .onActionStart((event: GestureEvent) => this.startDesktopPan(event))
          .onActionUpdate((event: GestureEvent) => this.moveDesktopPan(event))
          .onActionEnd(() => { this.directPanActive = false; })
          .onActionCancel(() => { this.directPanActive = false; }),
        PanGesture({ fingers: 1, distance: 5, isFingerCountLimited: true })
          .onActionStart((event: GestureEvent) => this.startDesktopDrag(event))
          .onActionUpdate((event: GestureEvent) => this.updateDesktopDrag(event))
          .onActionEnd((event: GestureEvent) => {
            this.updateDesktopDrag(event);
            this.releaseButton();
          })
          .onActionCancel(() => this.releaseButton()),
        TapGesture({ fingers: 2, distanceThreshold: 6, isFingerCountLimited: true })
          .onAction((event: GestureEvent) => this.tapDesktop(event, 'right')),
        TapGesture({ fingers: 1, distanceThreshold: 5, isFingerCountLimited: true })
          .onAction((event: GestureEvent) => this.tapDesktop(event, 'left'))));
  }

  @Builder
  private SessionPanel() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        this.BackControl('返回设备，保留当前会话', () => this.browseDevices());
        Column({ space: 3 }) {
          Text(this.hostName).fontSize(18).fontWeight(FontWeight.Bold).fontColor(INK).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
          Text((this.viewOnly ? '仅观看' : this.direct ? '直触' : '触控板') +
            (this.zoom > 1 ? ` · ${Math.round(this.zoom * 100)}%` : '')).fontSize(12).fontColor(MUTED).maxLines(1);
        }.alignItems(HorizontalAlign.Start).layoutWeight(1);
        Button({ type: ButtonType.Normal }) {
          Row({ space: 6 }) {
            Column().width(6).height(6).borderRadius(3).backgroundColor(this.hasFrames ? ACCENT : WAITING);
            Text(this.stats ? this.stats.split(' · ')[0] : '已连接').fontSize(13).fontColor(INK);
            this.Icon({ icon: ActionIcon.ChevronDown, tint: MUTED, size: 14 });
          }
        }.height(44).padding({ left: 10, right: 6 }).backgroundColor(PANEL).borderRadius(10)
          .accessibilityText('连接状态').onClick(() => this.showSessionSheet('status'));
      }.width('100%').padding({ left: 12, right: 12, top: 4 });
      Flex({ direction: this.useSideToolbar() ? (this.leftHanded ? FlexDirection.RowReverse : FlexDirection.Row) : FlexDirection.Column }) {
        Stack({ alignContent: Alignment.Center }) {
          XComponent({ id: 'airhand_video', type: XComponentType.SURFACE, controller: this.controller })
            .width(this.canvasWidth > 0 ? this.pictureWidth() : '100%')
            .height(this.canvasHeight > 0 ? this.pictureHeight() : '100%')
            .scale({ x: this.renderScale(), y: this.renderScale() }).translate(this.renderOffset())
            .hitTestBehavior(HitTestMode.None)
            .onLoad(() => {
              this.surfaceId = this.controller.getXComponentSurfaceId();
              this.attachSurface();
            })
            .onDestroy(() => {
              this.cancelDictation();
              this.closeKeyboard();
              this.cancelGesture(true);
              this.detachSurface();
              this.surfaceId = '';
            });
          if (!this.hasFrames || this.captureNotice) {
            Text(this.captureNotice || '等待电脑画面…').fontColor(INK).fontSize(14).padding(12)
              .backgroundColor(PANEL).borderRadius(10);
          }
          if (this.direct && !this.viewOnly && !this.hostTouch) {
            this.DesktopTouchPanel();
          } else {
            Stack() {
            }.width('100%').height('100%').hitTestBehavior(HitTestMode.Block)
              .onTouch((event: TouchEvent) => {
                if (this.direct && !this.viewOnly) {
                  this.forwardNativeTouch(event);
                } else {
                  this.onTouchPanel(event);
                }
              });
          }
          if (!this.keyboardOpen && this.hasFrames && this.zoom > 1 && this.mapPosition() !== undefined) {
            this.ViewportMiniMap();
          }
          if (this.voiceRecording) {
            this.Icon({ icon: ActionIcon.Microphone, tint: '#99E4F2EA', size: 32 });
          }
        }.layoutWeight(1).width(this.useSideToolbar() ? 'auto' : '100%').height(this.useSideToolbar() ? '100%' : 'auto')
          .backgroundColor(CANVAS).clip(true).borderRadius(12)
          .margin({ left: this.useSideToolbar() && this.leftHanded ? 8 : 0,
            right: this.useSideToolbar() && !this.leftHanded ? 8 : 0, bottom: this.useSideToolbar() ? 0 : 8 })
          .onAreaChange((_before: Area, after: Area) => this.updateCanvasSize(after));
        this.SessionActions();
      }.layoutWeight(1).width('100%').padding({ left: 8, right: 8 });
      if (this.inputNotice || this.typingNotice || this.soundNotice) {
        Text(this.inputNotice || this.typingNotice || this.soundNotice).fontColor(ERROR).fontSize(12).maxLines(2)
          .width('100%').padding({ left: 12, right: 12 });
      }
    }.width('100%').height('100%').padding({ bottom: 8 });
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
      }.width('100%').height('100%').backgroundColor(BG)
        .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT])
        .hitTestBehavior(HitTestMode.None).accessibilityLevel('no');
      Column() {
        if (this.shareStatus.request || this.shareStatus.phase === 'authorizing' || this.shareStatus.phase === 'sharing') {
          Column() {
            HostSharePanel({ status: this.shareStatus, prompt: true,
              onAccept: (id: string) => { this.closeKeyboard(); this.stopCodeEditing(); this.hostShare?.accept(id); },
              onDecline: (id: string) => { this.hostShare?.decline(id); },
              onStop: () => { this.hostShare?.endShare(); } });
          }.width('100%').constraintSize({ maxWidth: 920 }).padding({ top: 8, left: 16, right: 16 });
        }
        Stack({ alignContent: Alignment.TopStart }) {
          if (this.phase === 'live') {
            Column() {
              this.SessionPanel();
            }.width('100%').height('100%')
              .visibility(this.devicesOpen || this.relaySettingsOpen ? Visibility.Hidden : Visibility.Visible)
              .accessibilityLevel(this.sessionSheet || this.devicesOpen || this.relaySettingsOpen ? 'no-hide-descendants' : 'auto');
          }
          if (this.relaySettingsOpen) {
            this.RelaySettingsPanel();
          } else if (this.phase !== 'live' || this.devicesOpen) {
            Column() {
              this.ConnectionPanel();
            }.width('100%').height('100%').accessibilityLevel(this.sessionSheet ? 'no-hide-descendants' : 'auto');
          }
          if (this.sessionSheet) {
            this.SessionOverlay();
          }
        }.width('100%').layoutWeight(1)
          .onAreaChange((_old: Area, area: Area) => this.updateContentSize(area));
      }.width('100%').height('100%');
    }.width('100%').height('100%').backgroundColor(BG);
  }
}
