import { ConnectedController, HostShareStatus, idleHostShareStatus } from './HostShare';

const PANEL: string = '#1C2421';
const FIELD: string = '#242E29';
const BORDER: string = '#35443E';
const INK: string = '#F1F7F3';
const MUTED: string = '#ACBEB5';
const ACCENT: string = '#88EDBD';
const ACCENT_INK: string = '#0C261A';
const ERROR: string = '#FFAD97';

@Component
export struct HostSharePanel {
  @Prop status: HostShareStatus = idleHostShareStatus();
  @Prop prompt: boolean = false;
  onAccept: (id: string) => void = () => {};
  onDecline: (id: string) => void = () => {};
  onStop: () => void = () => {};
  onRotateCode: () => void = () => {};
  onRetry: () => void = () => {};
  @State private pairingVisible: boolean = false;

  @Builder
  private Identity() {
    Column({ space: 6 }) {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Text('本机控制码').fontSize(13).fontColor(MUTED).width('100%');
          Text(this.status.code || (this.status.phase === 'connecting' ? '正在获取…' : '—'))
            .fontSize(this.status.code ? 26 : 16).fontWeight(FontWeight.Medium).fontColor(INK)
            .fontFamily(this.status.code ? 'monospace' : '').maxLines(1).width('100%')
            .id('airhand_local_code');
        }.layoutWeight(1);
        if (this.status.phase === 'ready') {
          Button(this.pairingVisible ? '收起配对码' : '查看配对码', { type: ButtonType.Normal })
            .id('airhand_show_pairing').height(44).padding({ left: 12, right: 12 }).borderRadius(9)
            .fontColor(INK).backgroundColor(FIELD).onClick(() => { this.pairingVisible = !this.pairingVisible; });
        } else if (this.status.phase === 'offline') {
          Button('重试', { type: ButtonType.Normal }).height(44).borderRadius(9)
            .fontColor(INK).backgroundColor(FIELD).onClick(() => this.onRetry());
        }
      }.width('100%');
      if (this.pairingVisible && this.status.phase === 'ready') {
        Row({ space: 8 }) {
          Text(this.status.pairingLocked ? '配对已暂停' : (this.status.pairingCode || '—'))
            .fontColor(INK).fontSize(22).fontFamily('monospace').layoutWeight(1).id('airhand_local_pairing');
          Button('更换配对码', { type: ButtonType.Normal }).height(44).padding({ left: 12, right: 12 })
            .borderRadius(9).backgroundColor(FIELD).fontColor(INK).onClick(() => this.onRotateCode());
        }.width('100%');
        Text('首次连接时，把控制码和配对码提供给对方。').fontSize(13).fontColor(MUTED).width('100%');
      }
      if (this.status.message) {
        Text(this.status.message).fontSize(13).fontColor(MUTED).width('100%');
      }
    }.width('100%').padding({ left: 14, right: 14, top: 11, bottom: 11 }).borderRadius(14)
      .backgroundColor(PANEL).border({ width: 1, color: BORDER });
  }

  @Builder
  private Prompt() {
    Column({ space: 8 }) {
      if (this.status.phase === 'ready' && this.status.request) {
        ForEach([this.status.request], (request: ConnectedController) => {
          Column({ space: 8 }) {
            Text(`${request.name || '另一台设备'} 请求查看本机屏幕`)
              .id('airhand_share_request').fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK)
              .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis });
            if (request.safety) {
              Text(`安全校验码 ${request.safety}`).fontColor(MUTED).fontSize(13).width('100%');
            }
            Row({ space: 8 }) {
              Button('拒绝', { type: ButtonType.Normal }).id('airhand_share_decline').layoutWeight(1).height(44)
                .borderRadius(9).backgroundColor(FIELD).fontColor(INK)
                .onClick(() => this.onDecline(request.id));
              Button('共享屏幕', { type: ButtonType.Normal }).id('airhand_share_accept').layoutWeight(1).height(44)
                .borderRadius(9).backgroundColor(ACCENT).fontColor(ACCENT_INK)
                .onClick(() => this.onAccept(request.id));
            }.width('100%');
          }.width('100%');
        }, (request: ConnectedController) => request.id);
      } else {
        Row({ space: 10 }) {
          Text(this.status.phase === 'sharing' ? `正在向 ${this.status.viewer?.name || '对方'} 共享屏幕 · 仅观看` :
            '请在系统窗口确认共享屏幕').fontColor(INK).fontSize(15).fontWeight(FontWeight.Medium)
            .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis });
          Button(this.status.phase === 'sharing' ? '停止共享' : '取消共享', { type: ButtonType.Normal })
            .id('airhand_share_start_stop').height(44).padding({ left: 12, right: 12 }).borderRadius(9)
            .backgroundColor(FIELD).fontColor(ERROR).onClick(() => this.onStop());
        }.width('100%');
      }
    }.width('100%').padding(12).borderRadius(14).backgroundColor(PANEL).border({ width: 1, color: BORDER });
  }

  build() {
    if (this.prompt) {
      this.Prompt();
    } else {
      this.Identity();
    }
  }
}
