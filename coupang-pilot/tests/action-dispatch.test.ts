import { describe, test, expect, vi } from 'vitest';
import { ActionDispatcher } from '../src/main/ipc-handlers';

describe('ActionDispatcher', () => {
  test('click action dispatches to nativeInput with element frame center', async () => {
    const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
    const elements = [{ id: 'e3', role: 'AXButton', label: 'Save', frame: [100, 200, 80, 30] as [number, number, number, number] }];
    const dispatcher = new ActionDispatcher(mockInput, elements);

    await dispatcher.dispatch({ action: 'click', target: 'e3' });

    expect(mockInput.click).toHaveBeenCalledWith(140, 215);
  });

  test('type action dispatches to nativeInput.type', async () => {
    const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
    const dispatcher = new ActionDispatcher(mockInput, []);

    await dispatcher.dispatch({ action: 'type', text: '15000' });

    expect(mockInput.type).toHaveBeenCalledWith('15000');
  });

  test('key action dispatches to nativeInput.press', async () => {
    const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
    const dispatcher = new ActionDispatcher(mockInput, []);

    await dispatcher.dispatch({ action: 'key', keys: 'return' });

    expect(mockInput.press).toHaveBeenCalledWith('return');
  });

  test('scroll action dispatches to nativeInput.scroll', async () => {
    const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
    const elements = [{ id: 'e1', role: 'AXScrollArea', frame: [0, 0, 800, 600] as [number, number, number, number] }];
    const dispatcher = new ActionDispatcher(mockInput, elements);

    await dispatcher.dispatch({ action: 'scroll', target: 'e1', dy: -3 });

    expect(mockInput.scroll).toHaveBeenCalledWith(400, 300, -3);
  });

  test('wait action resolves after delay', async () => {
    vi.useFakeTimers();
    const mockInput = { click: vi.fn(), type: vi.fn(), press: vi.fn(), scroll: vi.fn() };
    const dispatcher = new ActionDispatcher(mockInput, []);

    const promise = dispatcher.dispatch({ action: 'wait', ms: 500 });
    vi.advanceTimersByTime(500);
    await promise;

    vi.useRealTimers();
  });
});
