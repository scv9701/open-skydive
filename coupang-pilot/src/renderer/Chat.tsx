import React, { useState, useRef, useEffect } from 'react';
import { MessageBubble, ChatMessage } from './MessageBubble';

interface ChatProps {
  messages: ChatMessage[];
  onSend: (text: string) => void;
}

export function Chat({ messages, onSend }: ChatProps) {
  const [input, setInput] = useState('');
  const listRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (listRef.current) {
      listRef.current.scrollTop = listRef.current.scrollHeight;
    }
  }, [messages]);

  const handleKeyDown = (e: React.KeyboardEvent) => {
    if (e.key === 'Enter' && !e.shiftKey && input.trim()) {
      e.preventDefault();
      onSend(input.trim());
      setInput('');
    }
  };

  return (
    <div style={{
      display: 'flex',
      flexDirection: 'column',
      height: '100%',
      backgroundColor: '#111827',
    }}>
      <div
        ref={listRef}
        style={{
          flex: 1,
          overflowY: 'auto',
          paddingTop: '12px',
        }}
      >
        {messages.map((msg, i) => (
          <MessageBubble key={i} message={msg} />
        ))}
      </div>
      <div style={{
        padding: '12px',
        borderTop: '1px solid #374151',
      }}>
        <input
          type="text"
          placeholder="명령을 입력하세요..."
          value={input}
          onChange={(e) => setInput(e.target.value)}
          onKeyDown={handleKeyDown}
          style={{
            width: '100%',
            padding: '10px 14px',
            borderRadius: '8px',
            border: '1px solid #4b5563',
            backgroundColor: '#1f2937',
            color: '#f3f4f6',
            fontSize: '14px',
            outline: 'none',
            fontFamily: 'system-ui, sans-serif',
            boxSizing: 'border-box',
          }}
        />
      </div>
    </div>
  );
}

export type { ChatMessage };
