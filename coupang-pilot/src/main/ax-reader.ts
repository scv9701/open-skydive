export interface Element {
  id: string;
  role: string;
  label?: string;
  value?: string;
  frame?: [number, number, number, number];
  enabled?: boolean;
}

let native: { readAccessibilityTree(pid: number): string } | null = null;

try {
  native = require('../native/coupang-native.node');
} catch {
  // native module not built yet — will fail gracefully at runtime
}

export function readAXTree(pid: number): Element[] {
  if (!native) {
    throw new Error('Native module not loaded. Run `npm run build:native` first.');
  }
  const json = native.readAccessibilityTree(pid);
  return JSON.parse(json);
}
