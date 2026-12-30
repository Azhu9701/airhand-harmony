export interface DesktopFrame {
  left: number;
  top: number;
  width: number;
  height: number;
}

// Prefer the edge away from the tools, with other corners available around a fold crease.
export function miniMapPosition(canvasWidth: number, canvasHeight: number, width: number, height: number,
  canvasLeft: number, canvasTop: number, creases: DesktopFrame[], preferLeft: boolean): ViewportOffset | undefined {
  const margin = 12;
  if (canvasWidth < width + margin * 2 || canvasHeight < height + margin * 2) {
    return undefined;
  }
  const right = canvasWidth - width - margin;
  const bottom = canvasHeight - height - margin;
  const primary = preferLeft ? margin : right;
  const alternate = preferLeft ? right : margin;
  const corners: ViewportOffset[] = [
    { x: primary, y: margin }, { x: alternate, y: margin },
    { x: primary, y: bottom }, { x: alternate, y: bottom }
  ];
  return corners.find((corner: ViewportOffset) => {
    const left = canvasLeft + corner.x;
    const top = canvasTop + corner.y;
    return !creases.some((crease: DesktopFrame) => left < crease.left + crease.width + 6 &&
      left + width + 6 > crease.left && top < crease.top + crease.height + 6 && top + height + 6 > crease.top);
  });
}

export interface ViewportOffset {
  x: number;
  y: number;
}

// During keyboard resize, move the desktop just enough to keep the last touched point visible.
export function revealTypingPoint(canvasWidth: number, canvasHeight: number, frame: DesktopFrame,
  point: ViewportOffset): ViewportOffset {
  const x = frame.left + point.x * frame.width;
  const y = frame.top + point.y * frame.height;
  const side = Math.min(24, canvasWidth * 0.10);
  const top = Math.min(16, canvasHeight * 0.10);
  const bottom = Math.min(48, canvasHeight * 0.25);
  return {
    x: clamp(x, side, canvasWidth - side) - x,
    y: clamp(y, top, canvasHeight - bottom) - y
  };
}

export function clamp(value: number, low: number, high: number): number {
  return Math.min(high, Math.max(low, value));
}

export function clampOffset(canvasWidth: number, canvasHeight: number,
  pictureWidth: number, pictureHeight: number, zoom: number, x: number, y: number): ViewportOffset {
  const limitX = Math.max(0, (pictureWidth * zoom - canvasWidth) / 2);
  const limitY = Math.max(0, (pictureHeight * zoom - canvasHeight) / 2);
  return { x: clamp(x, -limitX, limitX), y: clamp(y, -limitY, limitY) };
}

export function desktopFrame(canvasWidth: number, canvasHeight: number,
  pictureWidth: number, pictureHeight: number, zoom: number, x: number, y: number): DesktopFrame {
  const width = pictureWidth * zoom;
  const height = pictureHeight * zoom;
  return { left: (canvasWidth - width) / 2 + x, top: (canvasHeight - height) / 2 + y, width, height };
}

// Express the visible region as fractions of the complete remote desktop.
export function visibleDesktop(canvasWidth: number, canvasHeight: number, frame: DesktopFrame): DesktopFrame {
  const left = clamp(-frame.left / frame.width, 0, 1);
  const top = clamp(-frame.top / frame.height, 0, 1);
  const right = clamp((canvasWidth - frame.left) / frame.width, 0, 1);
  const bottom = clamp((canvasHeight - frame.top) / frame.height, 0, 1);
  return { left: left, top: top, width: right - left, height: bottom - top };
}

// As fitted picture dimensions change, keep the same remote point at the canvas center.
export function reframeOffset(previousWidth: number, previousHeight: number, width: number, height: number,
  x: number, y: number): ViewportOffset {
  return { x: x * width / previousWidth, y: y * height / previousHeight };
}

// Keep the same remote pixel under the fingers as their midpoint moves and their spacing changes.
export function zoomOffset(canvasWidth: number, canvasHeight: number, oldZoom: number, newZoom: number,
  offsetX: number, offsetY: number, fromX: number, fromY: number, toX: number, toY: number): ViewportOffset {
  const ratio = newZoom / oldZoom;
  const centerX = canvasWidth / 2;
  const centerY = canvasHeight / 2;
  return {
    x: toX - centerX - (fromX - centerX - offsetX) * ratio,
    y: toY - centerY - (fromY - centerY - offsetY) * ratio,
  };
}
