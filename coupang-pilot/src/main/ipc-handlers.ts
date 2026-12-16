export interface NativeInputLike {
  click(x: number, y: number): void;
  type(text: string): void;
  press(keys: string): void;
  scroll(x: number, y: number, dy: number): void;
}

export interface ElementLike {
  id: string;
  role: string;
  label?: string;
  frame?: [number, number, number, number];
}

export type ActionKind =
  | { action: 'click'; target: string }
  | { action: 'type'; text: string }
  | { action: 'key'; keys: string }
  | { action: 'scroll'; target?: string; dy: number }
  | { action: 'wait'; ms: number }
  | { action: 'done'; summary?: string }
  | { action: 'ask'; question: string };

export class ActionDispatcher {
  private input: NativeInputLike;
  private elements: ElementLike[];

  constructor(input: NativeInputLike, elements: ElementLike[]) {
    this.input = input;
    this.elements = elements;
  }

  updateElements(elements: ElementLike[]): void {
    this.elements = elements;
  }

  async dispatch(action: ActionKind): Promise<void> {
    switch (action.action) {
      case 'click': {
        const el = this.elements.find(e => e.id === action.target);
        if (!el?.frame) throw new Error(`Element ${action.target} not found or has no frame`);
        const [x, y, w, h] = el.frame;
        this.input.click(x + w / 2, y + h / 2);
        break;
      }
      case 'type':
        this.input.type(action.text);
        break;
      case 'key':
        this.input.press(action.keys);
        break;
      case 'scroll': {
        let cx = 400, cy = 300;
        if (action.target) {
          const el = this.elements.find(e => e.id === action.target);
          if (el?.frame) {
            const [x, y, w, h] = el.frame;
            cx = x + w / 2;
            cy = y + h / 2;
          }
        }
        this.input.scroll(cx, cy, action.dy);
        break;
      }
      case 'wait':
        await new Promise(resolve => setTimeout(resolve, action.ms));
        break;
      case 'done':
      case 'ask':
        break;
    }
  }
}
