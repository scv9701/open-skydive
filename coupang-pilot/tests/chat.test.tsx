// @vitest-environment happy-dom
import { describe, test, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import React from 'react';
import { Chat } from '../src/renderer/Chat';

describe('Chat', () => {
  test('renders input and sends message on Enter', () => {
    const mockSend = vi.fn();
    render(<Chat onSend={mockSend} messages={[]} />);

    const input = screen.getByPlaceholderText('명령을 입력하세요...');
    fireEvent.change(input, { target: { value: '오늘 매출 얼마야?' } });
    fireEvent.keyDown(input, { key: 'Enter' });

    expect(mockSend).toHaveBeenCalledWith('오늘 매출 얼마야?');
  });

  test('displays user and agent messages', () => {
    const messages = [
      { role: 'user' as const, text: '리뷰 보여줘' },
      { role: 'agent' as const, text: '3개 새 리뷰 있어.' },
    ];
    render(<Chat onSend={vi.fn()} messages={messages} />);

    expect(screen.getByText('리뷰 보여줘')).toBeDefined();
    expect(screen.getByText('3개 새 리뷰 있어.')).toBeDefined();
  });
});
