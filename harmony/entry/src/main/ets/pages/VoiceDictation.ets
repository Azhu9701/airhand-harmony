import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { speechRecognizer } from '@kit.CoreSpeechKit';

const MICROPHONE: Permissions = 'ohos.permission.MICROPHONE';
const START_TIMEOUT_MS = 8000;
const FINISH_TIMEOUT_MS = 5000;
const MAX_RECORDING_MS = 60000;
const SAMPLE_RATE = 16000;
const FRAME_BYTES = 640;
const MAX_AUDIO_BYTES = MAX_RECORDING_MS * SAMPLE_RATE * 2 / 1000;

enum DictationPhase {
  Starting,
  Recording,
  Finishing,
  Ready
}

class DictationHold {
  phase: DictationPhase = DictationPhase.Starting;
  released: boolean = false;
  timer: number = -1;
  engine?: speechRecognizer.SpeechRecognitionEngine;
  listening: boolean = false;
  capturer?: audio.AudioCapturer;
  captureStart?: Promise<void>;
  frame: Uint8Array = new Uint8Array(FRAME_BYTES);
  frameBytes: number = 0;
  totalBytes: number = 0;
  finalClauses: string[] = [];
  readonly id: string;
  readonly onResult: (text: string) => void;
  readonly onError: (message: string) => void;
  readonly onRecording?: () => void;

  constructor(id: string, onResult: (text: string) => void, onError: (message: string) => void,
    onRecording?: () => void) {
    this.id = id;
    this.onResult = onResult;
    this.onError = onError;
    this.onRecording = onRecording;
  }
}

/** A foreground press-to-talk session using the on-device Chinese recognizer. */
export class VoiceDictation {
  private hold?: DictationHold;
  private sequence: number = 0;
  private requestingPermission: boolean = false;
  private opening: Promise<void> = Promise.resolve();
  private closingAudio: Promise<void> = Promise.resolve();

  start(context: common.UIAbilityContext, onResult: (text: string) => void,
    onError: (message: string) => void, onRecording?: () => void): void {
    if (this.hold || this.requestingPermission) {
      return;
    }
    if (!canIUse('SystemCapability.AI.SpeechRecognizer')) {
      onError('当前设备不支持离线语音输入');
      return;
    }
    const hold = new DictationHold(`airhand_${Date.now()}_${++this.sequence}`, onResult, onError, onRecording);
    this.hold = hold;
    try {
      const manager = abilityAccessCtrl.createAtManager();
      if (manager.checkAccessTokenSync(context.applicationInfo.accessTokenId, MICROPHONE) !==
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.requestMicrophone(context, hold, manager);
        return;
      }
    } catch (error) {
      this.fail(hold, '无法检查麦克风权限', (error as BusinessError).code);
      return;
    }
    hold.timer = setTimeout(() => this.fail(hold, '语音输入启动超时，请重试'), START_TIMEOUT_MS);
    this.opening = this.opening.then(() => this.open(hold));
  }

  finish(): void {
    const hold = this.hold;
    if (!hold) {
      return;
    }
    hold.released = true;
    if (hold.phase === DictationPhase.Starting) {
      this.cancel();
    } else if (hold.phase === DictationPhase.Recording) {
      this.finishRecognition(hold);
    } else if (hold.phase === DictationPhase.Ready) {
      this.deliver(hold);
    }
  }

  cancel(): void {
    const hold = this.hold;
    if (hold) {
      this.hold = undefined;
      clearTimeout(hold.timer);
      this.stopAudio(hold);
      this.closeEngine(hold);
    }
  }

  private async requestMicrophone(context: common.UIAbilityContext, hold: DictationHold,
    manager: abilityAccessCtrl.AtManager): Promise<void> {
    this.requestingPermission = true;
    let message = '请在系统设置中允许 Airhand 使用麦克风';
    try {
      const permission = await manager.requestPermissionsFromUser(context, [MICROPHONE]);
      if (permission.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        // The system dialog interrupts the original touch. Start on a fresh hold.
        message = '麦克风已授权，请重新按住说话';
      }
    } catch (error) {
      console.warn(`Airhand microphone permission request failed (${(error as BusinessError).code})`);
    }
    this.requestingPermission = false;
    this.fail(hold, message);
  }

  private async open(hold: DictationHold): Promise<void> {
    await this.closingAudio;
    if (this.hold !== hold) {
      return;
    }
    try {
      const engine = await speechRecognizer.createEngine({ language: 'zh-CN', online: 1 });
      if (this.hold !== hold) {
        this.shutdownEngine(engine);
        return;
      }
      hold.engine = engine;
      const capturer = await audio.createAudioCapturer({
        streamInfo: {
          samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
          channels: audio.AudioChannel.CHANNEL_1,
          sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
        },
        capturerInfo: { source: audio.SourceType.SOURCE_TYPE_VOICE_RECOGNITION, capturerFlags: 0 }
      });
      if (this.hold !== hold) {
        await this.releaseCapturer(capturer);
        return;
      }
      hold.capturer = capturer;
      capturer.on('readData', (buffer: ArrayBuffer): void => this.writeAudio(hold, buffer));
      capturer.on('stateChange', (state: audio.AudioState): void => {
        if ((hold.phase === DictationPhase.Starting || hold.phase === DictationPhase.Recording) &&
          (state === audio.AudioState.STATE_PAUSED || state === audio.AudioState.STATE_STOPPED ||
            state === audio.AudioState.STATE_RELEASED || state === audio.AudioState.STATE_INVALID)) {
          this.fail(hold, '麦克风录音已中断，请重试');
        }
      });
      const listener: speechRecognizer.RecognitionListener = {
        onStart: (sessionId: string, _message: string): void => {
          if (sessionId === hold.id) {
            this.startAudio(hold, capturer);
          }
        },
        onEvent: (_sessionId: string, _eventCode: number, _message: string): void => {},
        onResult: (sessionId: string, result: speechRecognizer.SpeechRecognitionResult): void => {
          if (this.hold === hold && sessionId === hold.id && hold.phase !== DictationPhase.Ready &&
            result.isFinal && result.result.trim().length > 0) {
            hold.finalClauses.push(result.result);
          }
        },
        onComplete: (sessionId: string, _message: string): void => {
          if (sessionId === hold.id) {
            this.recognitionComplete(hold);
          }
        },
        onError: (sessionId: string, code: number, _message: string): void => {
          if (sessionId === hold.id && hold.phase !== DictationPhase.Ready) {
            this.fail(hold, '语音识别失败，请重试', code);
          }
        }
      };
      engine.setListener(listener);
      hold.listening = true;
      engine.startListening({
        sessionId: hold.id,
        audioInfo: { audioType: 'pcm', sampleRate: SAMPLE_RATE, soundChannel: 1, sampleBit: 16 },
        // The app owns microphone capture and supplies PCM through writeAudio.
        extraParams: { recognitionMode: 1 }
      });
    } catch (error) {
      this.fail(hold, '无法启动离线语音输入，请重试', (error as BusinessError).code);
    }
  }

  private async startAudio(hold: DictationHold, capturer: audio.AudioCapturer): Promise<void> {
    if (this.hold !== hold || hold.phase !== DictationPhase.Starting || hold.captureStart) {
      return;
    }
    try {
      hold.captureStart = capturer.start();
      await hold.captureStart;
    } catch (error) {
      this.fail(hold, '无法开始麦克风录音，请重试', (error as BusinessError).code);
      return;
    }
    if (this.hold !== hold || hold.phase !== DictationPhase.Starting) {
      return;
    }
    hold.phase = DictationPhase.Recording;
    clearTimeout(hold.timer);
    hold.timer = setTimeout(() => this.finishRecognition(hold), MAX_RECORDING_MS);
    hold.onRecording?.();
  }

  private writeAudio(hold: DictationHold, buffer: ArrayBuffer): void {
    const engine = hold.engine;
    if (this.hold !== hold || hold.phase !== DictationPhase.Recording || !engine) {
      return;
    }
    const data = new Uint8Array(buffer);
    try {
      let offset = 0;
      while (offset < data.length && this.hold === hold && hold.phase === DictationPhase.Recording) {
        const copied = Math.min(FRAME_BYTES - hold.frameBytes, data.length - offset);
        hold.frame.set(data.subarray(offset, offset + copied), hold.frameBytes);
        offset += copied;
        hold.frameBytes += copied;
        if (hold.frameBytes === FRAME_BYTES) {
          const frame = hold.frame;
          hold.frame = new Uint8Array(FRAME_BYTES);
          hold.frameBytes = 0;
          hold.totalBytes += FRAME_BYTES;
          engine.writeAudio(hold.id, frame);
          if (hold.totalBytes >= MAX_AUDIO_BYTES) {
            this.finishRecognition(hold);
          }
        }
      }
    } catch (error) {
      this.fail(hold, '无法处理麦克风录音，请重试', (error as BusinessError).code);
    }
  }

  private finishRecognition(hold: DictationHold): void {
    const engine = hold.engine;
    if (this.hold !== hold || hold.phase !== DictationPhase.Recording || !engine) {
      return;
    }
    hold.phase = DictationPhase.Finishing;
    clearTimeout(hold.timer);
    this.stopAudio(hold);
    hold.timer = setTimeout(() => this.fail(hold, '语音识别超时，请重试'), FINISH_TIMEOUT_MS);
    try {
      if (hold.frameBytes > 0) {
        // The recognizer only accepts complete frames. The unused bytes are zeroed PCM silence.
        engine.writeAudio(hold.id, hold.frame);
      }
      if (this.hold === hold && hold.phase === DictationPhase.Finishing) {
        engine.finish(hold.id);
      }
    } catch (error) {
      this.fail(hold, '语音识别失败，请重试', (error as BusinessError).code);
    }
  }

  private recognitionComplete(hold: DictationHold): void {
    if (this.hold !== hold || hold.phase === DictationPhase.Ready) {
      return;
    }
    hold.phase = DictationPhase.Ready;
    hold.listening = false;
    clearTimeout(hold.timer);
    this.stopAudio(hold);
    this.closeEngine(hold);
    if (hold.released) {
      this.deliver(hold);
    }
  }

  private deliver(hold: DictationHold): void {
    this.hold = undefined;
    const text = hold.finalClauses.join('').trim();
    if (text.length === 0) {
      hold.onError('没听清，请再试一次');
    } else {
      hold.onResult(text);
    }
  }

  private fail(hold: DictationHold, message: string, code?: number): void {
    if (this.hold !== hold) {
      return;
    }
    this.cancel();
    if (code !== undefined) {
      console.warn(`Airhand voice dictation failed (${code})`);
    }
    hold.onError(message);
  }

  private stopAudio(hold: DictationHold): void {
    const capturer = hold.capturer;
    if (!capturer) {
      return;
    }
    hold.capturer = undefined;
    this.closingAudio = this.releaseCapturer(capturer, hold.captureStart);
  }

  private async releaseCapturer(capturer: audio.AudioCapturer, starting?: Promise<void>): Promise<void> {
    try {
      capturer.off('readData');
      capturer.off('stateChange');
    } catch {
      // Session guards also ignore any already queued capture callbacks.
    }
    try {
      await this.stopAndRelease(capturer);
    } catch {
      // If release raced with native startup, retry as soon as that operation settles.
      await starting?.catch(() => {});
      try {
        await this.stopAndRelease(capturer);
      } catch (error) {
        console.warn(`Airhand microphone release failed (${(error as BusinessError).code})`);
      }
    }
  }

  private async stopAndRelease(capturer: audio.AudioCapturer): Promise<void> {
    try {
      const state = capturer.state;
      if (state === audio.AudioState.STATE_RUNNING || state === audio.AudioState.STATE_PAUSED) {
        await capturer.stop();
      }
    } catch {
      // Releasing the audio handle also stops capture.
    }
    await capturer.release();
  }

  private closeEngine(hold: DictationHold): void {
    const engine = hold.engine;
    hold.engine = undefined;
    if (!engine) {
      return;
    }
    if (hold.listening) {
      try {
        engine.cancel(hold.id);
      } catch {
        // Shutdown still releases the engine if the session already ended.
      }
    }
    this.shutdownEngine(engine);
  }

  private shutdownEngine(engine: speechRecognizer.SpeechRecognitionEngine): void {
    try {
      engine.shutdown();
    } catch (error) {
      console.warn(`Airhand speech engine release failed (${(error as BusinessError).code})`);
    }
  }
}
