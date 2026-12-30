import { common, UIAbility } from '@kit.AbilityKit';
import { display, window } from '@kit.ArkUI';

const SESSION_LIVE = 'airhandSessionLive';
const SESSION_LIVE_CHANGED = 'airhandSessionLiveChanged';
const WIDE = 'airhandWide';
const FOLD_STATUS = 'airhandFoldStatus';
const FOLD_CREASES = 'airhandFoldCreases';
const KEYBOARD_INSET = 'airhandKeyboardInset';
const WINDOW_HEIGHT = 'airhandWindowHeight';
const SYSTEM_BAR_COLOR = '#141918';

// Window-relative vp, using the same origin as ArkUI Area.globalPosition.
export interface FoldCrease {
  left: number;
  top: number;
  width: number;
  height: number;
}

// Publish session changes from the page through its host ability context.
export function setAirhandSessionLive(context: common.Context, live: boolean): void {
  AppStorage.setOrCreate<boolean>(SESSION_LIVE, live);
  context.eventHub.emit(SESSION_LIVE_CHANGED);
}

export default class EntryAbility extends UIAbility {
  private mainWindow?: window.Window;
  private foreground: boolean = false;
  private isFoldable: boolean = false;
  private removeMetricsListeners: Array<() => void> = [];
  private keepScreenOnUpdate: Promise<void> = Promise.resolve();

  private readonly onSizeChange = (size: window.Size): void => {
    this.refreshWindowMetrics(size);
  };

  private readonly onGeometryChange = (): void => {
    this.refreshWindowMetrics();
  };

  private readonly onFoldStatusChange = (status: display.FoldStatus): void => {
    if (!this.isFoldable) {
      return;
    }
    // Expose the native enum as a number, including UNKNOWN for non-folding devices.
    AppStorage.setOrCreate<number>(FOLD_STATUS, status);
    this.refreshWindowMetrics();
  };

  private readonly onAvoidAreaChange = (options: window.AvoidAreaOptions): void => {
    if (options.type === window.AvoidAreaType.TYPE_KEYBOARD) {
      this.refreshWindowMetrics(undefined, options.area);
    }
  };

  private readonly onSessionLiveChange = (): void => {
    this.updateKeepScreenOn();
  };

  onWindowStageCreate(stage: window.WindowStage): void {
    AppStorage.setOrCreate<boolean>(WIDE, false);
    AppStorage.setOrCreate<number>(FOLD_STATUS, display.FoldStatus.FOLD_STATUS_UNKNOWN);
    AppStorage.setOrCreate<boolean>(SESSION_LIVE, false);
    this.clearWindowMetrics();
    this.context.eventHub.on(SESSION_LIVE_CHANGED, this.onSessionLiveChange);
    try {
      this.mainWindow = stage.getMainWindowSync();
    } catch {
      console.warn('Airhand could not obtain the main window');
    }
    try {
      this.isFoldable = display.isFoldable();
    } catch {
      console.warn('Airhand could not detect foldable display support');
    }
    const mainWindow = this.mainWindow;
    if (mainWindow) {
      this.observeMetrics(() => mainWindow.on('windowSizeChange', this.onSizeChange),
        () => mainWindow.off('windowSizeChange', this.onSizeChange));
      this.observeMetrics(() => mainWindow.on('windowRectChange', this.onGeometryChange),
        () => mainWindow.off('windowRectChange', this.onGeometryChange));
      this.observeMetrics(() => mainWindow.on('displayIdChange', this.onGeometryChange),
        () => mainWindow.off('displayIdChange', this.onGeometryChange));
      this.observeMetrics(() => mainWindow.on('avoidAreaChange', this.onAvoidAreaChange),
        () => mainWindow.off('avoidAreaChange', this.onAvoidAreaChange));
      this.observeMetrics(() => display.on('change', this.onGeometryChange),
        () => display.off('change', this.onGeometryChange));
    }
    if (this.isFoldable) {
      this.observeMetrics(() => display.on('foldStatusChange', this.onFoldStatusChange),
        () => display.off('foldStatusChange', this.onFoldStatusChange));
      // Fold status can change before the display switches to its new mode.
      this.observeMetrics(() => display.on('foldDisplayModeChange', this.onGeometryChange),
        () => display.off('foldDisplayModeChange', this.onGeometryChange));
    }
    this.refreshFoldStatus();
    this.refreshWindowMetrics();
    this.updateKeepScreenOn();
    stage.loadContent('pages/Index').then(async (): Promise<void> => {
      if (mainWindow && this.mainWindow === mainWindow) {
        await this.applyWindowColors(mainWindow);
      }
    }).catch(() => {
      console.warn('Airhand could not load the main window content');
    });
  }

  onForeground(): void {
    this.foreground = true;
    this.refreshFoldStatus();
    this.refreshWindowMetrics();
    this.updateKeepScreenOn();
  }

  onBackground(): void {
    this.foreground = false;
    this.updateKeepScreenOn();
  }

  onWindowStageWillDestroy(_stage: window.WindowStage): void {
    this.foreground = false;
    this.updateKeepScreenOn();
    this.context.eventHub.off(SESSION_LIVE_CHANGED, this.onSessionLiveChange);
    this.mainWindow = undefined;
    this.isFoldable = false;
    for (const removeListener of this.removeMetricsListeners) {
      try {
        removeListener();
      } catch {
        console.warn('Airhand could not remove a window metrics listener');
      }
    }
    this.removeMetricsListeners = [];
    this.clearWindowMetrics();
    AppStorage.setOrCreate<boolean>(SESSION_LIVE, false);
  }

  private observeMetrics(subscribe: () => void, unsubscribe: () => void): void {
    try {
      subscribe();
      this.removeMetricsListeners.push(unsubscribe);
    } catch {
      console.warn('Airhand could not subscribe to a window metrics event');
    }
  }

  private clearWindowMetrics(): void {
    this.publishFoldCreases([]);
    AppStorage.setOrCreate<number>(KEYBOARD_INSET, 0);
    AppStorage.setOrCreate<number>(WINDOW_HEIGHT, 0);
  }

  private refreshWindowMetrics(size?: window.Size, keyboardArea?: window.AvoidArea): void {
    const mainWindow = this.mainWindow;
    if (!mainWindow) {
      return;
    }
    try {
      const properties = mainWindow.getWindowProperties();
      const windowSize = size ?? properties.windowRect;
      AppStorage.setOrCreate<boolean>(WIDE, windowSize.width > windowSize.height);
      const density = this.getWindowDensity(mainWindow, properties.displayId);
      if (windowSize.height <= 0 || !Number.isFinite(density) || density <= 0) {
        this.clearWindowMetrics();
        return;
      }
      AppStorage.setOrCreate<number>(WINDOW_HEIGHT, windowSize.height / density);
      this.publishFoldCreases(this.readFoldCreases(properties, windowSize, density));
      this.refreshKeyboardInset(mainWindow, windowSize.height, density, keyboardArea);
    } catch {
      if (size) {
        AppStorage.setOrCreate<boolean>(WIDE, size.width > size.height);
      }
      this.clearWindowMetrics();
      console.warn('Airhand could not read the main window geometry');
    }
  }

  private getWindowDisplay(displayId?: number): display.Display {
    return displayId === undefined ? display.getDefaultDisplaySync() : display.getDisplayByIdSync(displayId);
  }

  private getWindowDensity(mainWindow: window.Window, displayId?: number): number {
    try {
      const density = mainWindow.getWindowDensityInfo().customDensity;
      if (Number.isFinite(density) && density > 0) {
        return density;
      }
    } catch {
      // Some devices only expose the display's logical density.
    }
    return this.getWindowDisplay(displayId).densityPixels;
  }

  private readFoldCreases(properties: window.WindowProperties, size: window.Size, density: number): FoldCrease[] {
    if (!this.isFoldable) {
      return [];
    }
    try {
      const currentDisplay = this.getWindowDisplay(properties.displayId);
      // The live rectangles already account for the current display orientation and mode.
      const region = currentDisplay.getLiveCreaseRegion();
      if (region.displayId !== currentDisplay.id) {
        return [];
      }
      const windowRect = properties.windowRect;
      const windowRight = windowRect.left + size.width;
      const windowBottom = windowRect.top + size.height;
      const creases: FoldCrease[] = [];
      for (const crease of region.creaseRects) {
        const left = Math.max(crease.left, windowRect.left);
        const top = Math.max(crease.top, windowRect.top);
        const right = Math.min(crease.left + crease.width, windowRight);
        const bottom = Math.min(crease.top + crease.height, windowBottom);
        if (right > left && bottom > top) {
          creases.push({
            left: (left - windowRect.left) / density,
            top: (top - windowRect.top) / density,
            width: (right - left) / density,
            height: (bottom - top) / density
          });
        }
      }
      return creases;
    } catch {
      return [];
    }
  }

  private publishFoldCreases(creases: FoldCrease[]): void {
    const previous = AppStorage.get<FoldCrease[]>(FOLD_CREASES);
    if (previous && previous.length === creases.length && creases.every((crease: FoldCrease, index: number) => {
      const existing = previous[index];
      return existing.left === crease.left && existing.top === crease.top &&
        existing.width === crease.width && existing.height === crease.height;
    })) {
      return;
    }
    AppStorage.setOrCreate<FoldCrease[]>(FOLD_CREASES, creases);
  }

  private refreshKeyboardInset(mainWindow: window.Window, height: number, density: number,
    keyboardArea?: window.AvoidArea): void {
    try {
      const area = keyboardArea ?? mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD);
      const bottom = area.bottomRect;
      if (area.visible && bottom.width > 0 && bottom.height > 0) {
        AppStorage.setOrCreate<number>(KEYBOARD_INSET, Math.min(bottom.height, height) / density);
        return;
      }
    } catch {
      // Treat unavailable keyboard geometry like an empty avoid area.
    }
    AppStorage.setOrCreate<number>(KEYBOARD_INSET, 0);
  }

  private async applyWindowColors(mainWindow: window.Window): Promise<void> {
    // The window background color can only be set after the page has loaded.
    try {
      mainWindow.setWindowBackgroundColor(SYSTEM_BAR_COLOR);
    } catch {
      console.warn('Airhand could not set the main window background color');
    }
    try {
      await mainWindow.setWindowSystemBarProperties({
        statusBarColor: SYSTEM_BAR_COLOR,
        statusBarContentColor: '#FFFFFF',
        navigationBarColor: SYSTEM_BAR_COLOR,
        navigationBarContentColor: '#FFFFFF'
      });
    } catch {
      console.warn('Airhand could not set the main window system bar colors');
    }
  }

  private refreshFoldStatus(): void {
    if (this.isFoldable) {
      try {
        AppStorage.setOrCreate<number>(FOLD_STATUS, display.getFoldStatus());
      } catch {
        console.warn('Airhand could not read the fold status');
      }
    }
  }

  private updateKeepScreenOn(): void {
    const mainWindow = this.mainWindow;
    if (!mainWindow) {
      return;
    }
    // Serialize window writes so a late enable cannot undo a background or disconnect update.
    this.keepScreenOnUpdate = this.keepScreenOnUpdate.then(async (): Promise<void> => {
      const keepScreenOn = this.mainWindow === mainWindow && this.foreground &&
        AppStorage.get<boolean>(SESSION_LIVE) === true;
      if (mainWindow.getWindowProperties().isKeepScreenOn !== keepScreenOn) {
        await mainWindow.setWindowKeepScreenOn(keepScreenOn);
      }
    }).catch(() => {
      if (this.mainWindow === mainWindow) {
        console.warn('Airhand could not update the main window keep-screen-on setting');
      }
    });
  }
}
