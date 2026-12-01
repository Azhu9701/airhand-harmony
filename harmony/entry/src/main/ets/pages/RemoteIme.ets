import { inputMethod } from '@kit.IMEKit';

export interface RemoteImeCallbacks {
  onText: (text: string) => void;
  onKey: (code: string, count: number) => void;
  onClosed: () => void;
  onError: () => void;
}

interface RemoteImeSession {
  callbacks: RemoteImeCallbacks;
  unsubscribe: (() => void)[];
  controller?: inputMethod.InputMethodController;
}

export class RemoteIme {
  private static owner: RemoteIme | undefined;
  private static transition: Promise<void> = Promise.resolve();
  private session: RemoteImeSession | undefined;

  open(callbacks: RemoteImeCallbacks): void {
    if (this.session) {
      return;
    }
    if (RemoteIme.owner) {
      callbacks.onError();
      return;
    }

    const session: RemoteImeSession = { callbacks: callbacks, unsubscribe: [] };
    this.session = session;
    RemoteIme.owner = this;
    RemoteIme.enqueue(() => this.attach(session));
  }

  close(): void {
    const session = this.session;
    if (!session) {
      return;
    }
    this.session = undefined;
    RemoteIme.owner = undefined;
    RemoteIme.enqueue(() => this.detach(session));
  }

  private static enqueue(operation: () => Promise<void>): void {
    // The native controller is shared. Finish each attach or detach before starting the next.
    RemoteIme.transition = RemoteIme.transition.then(operation).catch((): void => {
      console.warn('Airhand system keyboard callback failed');
    });
  }

  private async attach(session: RemoteImeSession): Promise<void> {
    if (this.session !== session) {
      return;
    }
    try {
      const controller = inputMethod.getController();
      const config: inputMethod.TextConfig = {
        inputAttribute: {
          textInputType: inputMethod.TextInputType.TEXT,
          enterKeyType: inputMethod.EnterKeyType.NEWLINE
        },
        newEditBox: true
      };
      // Text listeners require attachment. Register them before showing the keyboard.
      await controller.attach(false, config);
      session.controller = controller;
      if (this.session !== session) {
        return;
      }
      if (this.listen(controller, session)) {
        await controller.showTextInput(inputMethod.RequestKeyboardReason.TOUCH);
        return;
      }
    } catch (_) {
      console.warn('Airhand system keyboard could not be opened');
    }
    if (this.session === session) {
      this.close();
      session.callbacks.onError();
    }
  }

  private async detach(session: RemoteImeSession): Promise<void> {
    for (const unsubscribe of session.unsubscribe) {
      try {
        unsubscribe();
      } catch (_) {
        console.warn('Airhand system keyboard listener could not be removed');
      }
    }
    if (session.controller) {
      try {
        await session.controller.detach();
      } catch (_) {
        // The system may already have detached the editor on focus loss.
      }
    }
  }

  private listen(controller: inputMethod.InputMethodController, session: RemoteImeSession): boolean {
    const sendKey = (code: string, count: number): void => {
      if (this.session === session && Number.isInteger(count) && count > 0) {
        session.callbacks.onKey(code, count);
      }
    };
    const onStatus = (status: inputMethod.KeyboardStatus): void => {
      if (status === inputMethod.KeyboardStatus.HIDE && this.session === session) {
        this.close();
        session.callbacks.onClosed();
      }
    };
    const insertText = (text: string): void => {
      if (this.session !== session || !text) {
        return;
      }
      if (text === '\n' || text === '\r' || text === '\r\n') {
        sendKey('Enter', 1);
        return;
      }
      session.callbacks.onText(text);
    };
    const deleteLeft = (count: number): void => sendKey('Backspace', count);
    const deleteRight = (count: number): void => sendKey('Delete', count);
    const functionKey = (_key: inputMethod.FunctionKey): void => sendKey('Enter', 1);
    const moveCursor = (direction: inputMethod.Direction): void => {
      switch (direction) {
        case inputMethod.Direction.CURSOR_UP: sendKey('ArrowUp', 1); break;
        case inputMethod.Direction.CURSOR_DOWN: sendKey('ArrowDown', 1); break;
        case inputMethod.Direction.CURSOR_LEFT: sendKey('ArrowLeft', 1); break;
        case inputMethod.Direction.CURSOR_RIGHT: sendKey('ArrowRight', 1); break;
      }
    };
    const emptyText = (_length: number): string => '';
    const cursorIndex = (): number => 0;

    try {
      controller.on('sendKeyboardStatus', onStatus);
      session.unsubscribe.push(() => controller.off('sendKeyboardStatus', onStatus));
      // Leave editor-side preview disabled so the IME owns composition and delivers commits via insertText.
      controller.on('insertText', insertText);
      session.unsubscribe.push(() => controller.off('insertText', insertText));
      controller.on('deleteLeft', deleteLeft);
      session.unsubscribe.push(() => controller.off('deleteLeft', deleteLeft));
      controller.on('deleteRight', deleteRight);
      session.unsubscribe.push(() => controller.off('deleteRight', deleteRight));
      controller.on('sendFunctionKey', functionKey);
      session.unsubscribe.push(() => controller.off('sendFunctionKey', functionKey));
      controller.on('moveCursor', moveCursor);
      session.unsubscribe.push(() => controller.off('moveCursor', moveCursor));
      controller.on('getLeftTextOfCursor', emptyText);
      session.unsubscribe.push(() => controller.off('getLeftTextOfCursor', emptyText));
      controller.on('getRightTextOfCursor', emptyText);
      session.unsubscribe.push(() => controller.off('getRightTextOfCursor', emptyText));
      controller.on('getTextIndexAtCursor', cursorIndex);
      session.unsubscribe.push(() => controller.off('getTextIndexAtCursor', cursorIndex));
      return true;
    } catch (_) {
      console.warn('Airhand system keyboard listener could not be registered');
      return false;
    }
  }
}
