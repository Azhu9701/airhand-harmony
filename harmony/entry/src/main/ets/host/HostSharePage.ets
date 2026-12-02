import { RelayConfig } from '../pages/RelayConfig';
import { HostShare, HostShareStatus, idleHostShareStatus } from './HostShare';

const BG: string = '#141918';
const PANEL: string = '#1C2421';
const FIELD: string = '#242E29';
const BORDER: string = '#35443E';
const INK: string = '#F1F7F3';
const MUTED: string = '#ACBEB5';
const ACCENT: string = '#88EDBD';
const ACCENT_INK: string = '#0C261A';
const ERROR: string = '#FFAD97';

interface ShareCodeOptions {
  label: string;
  code: string;
}

@Component
export struct HostSharePage {
  @Prop relay: RelayConfig = { server: '', fingerprint: '' };
  onBack: () => void = () => {};
  @State private status: HostShareStatus = idleHostShareStatus();
  private share: HostShare | undefined = undefined;

  aboutToAppear(): void {
    this.share = new HostShare((status: HostShareStatus): void => {
      if (this.share) {
        this.status = status;
      }
    }, this.getUIContext().getHostContext()?.filesDir ?? '');
  }

  aboutToDisappear(): void {
    const share = this.share;
    this.share = undefined;
    share?.stop();
  }

  private stateText(): string {
    switch (this.status.phase) {
      case 'authorizing': return '请在系统窗口选择手机屏幕并确认共享';
      case 'connecting': return '屏幕已授权，正在连接中继';
      case 'sharing': return this.status.controllers.length === 0 ? '正在等待电脑连接' : '正在共享屏幕 · 仅观看';
      default: return '在电脑上的 Airhand 输入此页显示的控制码和配对码。';
    }
  }

  private toggleSharing(): void {
    if (this.status.phase === 'idle') {
      this.share?.start(this.relay);
    } else {
      this.share?.stop();
    }
  }

  @Builder
  private ShareCode($$: ShareCodeOptions) {
    Column({ space: 6 }) {
      Text($$.label).fontSize(13).fontColor(MUTED);
      Text($$.code || '—').fontSize(26).fontWeight(FontWeight.Medium).fontColor(INK)
        .fontFamily('monospace').maxLines(1).minFontSize(19);
    }.layoutWeight(1).height(84).justifyContent(FlexAlign.Center).backgroundColor(BG).borderRadius(10);
  }

  @Builder
  private ConnectedMac() {
    Column({ space: 10 }) {
      if (this.status.controllers.length === 1) {
        Text(this.status.controllers[0].name || '已连接的电脑').fontColor(INK).fontSize(18).fontWeight(FontWeight.Medium)
          .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis });
        if (this.status.controllers[0].safety) {
          Text(`安全校验码 ${this.status.controllers[0].safety}`).fontColor(MUTED).fontSize(13).width('100%');
        }
      } else {
        Text(`已连接 ${this.status.controllers.length} 台电脑`).fontColor(INK).fontSize(16).width('100%');
      }
    }.width('100%').padding(16).borderRadius(14).backgroundColor(PANEL);
  }

  build() {
    Column() {
      Row({ space: 12 }) {
        Button('返回', { type: ButtonType.Normal }).height(44).borderRadius(10).fontColor(INK)
          .backgroundColor(FIELD).onClick(() => this.onBack());
        Text('共享手机屏幕').fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1);
      }.width('100%').height(54).padding({ left: 16, right: 16 });
      Scroll() {
        Column({ space: 14 }) {
          Column({ space: 12 }) {
            Text(this.stateText()).width('100%').fontSize(16).fontColor(INK).fontWeight(FontWeight.Medium);
            if (this.status.phase === 'sharing' && this.status.controllers.length === 0) {
              Row({ space: 10 }) {
                this.ShareCode({ label: '控制码', code: this.status.code });
                this.ShareCode({ label: '配对码', code: this.status.pairingCode });
              }.width('100%');
              if (this.status.pairingLocked) {
                Text('输错次数过多，配对已暂停。').fontColor(ERROR).fontSize(13).width('100%');
              }
              Button('更换配对码', { type: ButtonType.Normal }).width('100%').height(44).borderRadius(10)
                .backgroundColor(FIELD).fontColor(INK).onClick(() => this.share?.refreshPairingCode());
            } else if (this.status.phase === 'idle') {
              Text('电脑连接后可观看手机屏幕。你可以随时在本机停止共享。')
                .fontSize(14).fontColor(MUTED).width('100%').lineHeight(21);
            }
          }.width('100%').padding(16).borderRadius(14).backgroundColor(PANEL)
            .border({ width: 1, color: BORDER });
          if (this.status.controllers.length > 0) {
            this.ConnectedMac();
          }
          if (this.status.message) {
            Text(this.status.message).fontColor(ERROR).fontSize(14).width('100%').lineHeight(21);
          }
        }.width('100%').constraintSize({ maxWidth: 520 }).padding({ top: 12, bottom: 18, left: 16, right: 16 });
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto);
      Column() {
        Button(this.status.phase === 'idle' ? '开始共享' : this.status.phase === 'sharing' ? '停止共享' : '取消共享',
          { type: ButtonType.Normal }).id('airhand_share_start_stop').width('100%').height(50).borderRadius(12)
          .backgroundColor(this.status.phase === 'idle' ? ACCENT : FIELD)
          .fontColor(this.status.phase === 'idle' ? ACCENT_INK : ERROR).fontSize(16).fontWeight(FontWeight.Medium)
          .onClick(() => this.toggleSharing());
      }.width('100%').constraintSize({ maxWidth: 520 }).padding({ top: 4, bottom: 12, left: 16, right: 16 });
    }.width('100%').height('100%').backgroundColor(BG);
  }
}
