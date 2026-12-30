import { vibrator } from '@kit.SensorServiceKit';

export class TouchFeedback {
  private lastPulse: number = 0;

  pulse(duration: number): void {
    const now = Date.now();
    if (now - this.lastPulse < 80) {
      return;
    }
    this.lastPulse = now;
    try {
      vibrator.startVibration({ type: 'time', duration: duration }, { usage: 'touch' }).catch(() => {});
    } catch {
      // Touch still works on devices without a vibration motor.
    }
  }
}
