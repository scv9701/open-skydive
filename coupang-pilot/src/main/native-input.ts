let native: {
  nativeMouseMove(x: number, y: number): void;
  nativeMouseClick(x: number, y: number): void;
  nativeKeyType(text: string): void;
  nativeKeyPress(keys: string): void;
  nativeScroll(x: number, y: number, dy: number): void;
} | null = null;

try {
  native = require('../native/coupang-native.node');
} catch {
  // native module not built yet
}

export function mouseMove(x: number, y: number): void {
  if (!native) throw new Error('Native module not loaded.');
  native.nativeMouseMove(x, y);
}

export function mouseClick(x: number, y: number): void {
  if (!native) throw new Error('Native module not loaded.');
  native.nativeMouseClick(x, y);
}

export function keyType(text: string): void {
  if (!native) throw new Error('Native module not loaded.');
  native.nativeKeyType(text);
}

export function keyPress(keys: string): void {
  if (!native) throw new Error('Native module not loaded.');
  native.nativeKeyPress(keys);
}

export function scroll(x: number, y: number, dy: number): void {
  if (!native) throw new Error('Native module not loaded.');
  native.nativeScroll(x, y, dy);
}
