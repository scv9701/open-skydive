import React from 'react';

export interface ChatMessage {
  role: 'user' | 'agent';
  text: string;
}

export function MessageBubble({ message }: { message: ChatMessage }) {
  const isUser = message.role === 'user';
  return (
    <div style={{
      display: 'flex',
      justifyContent: isUser ? 'flex-end' : 'flex-start',
      marginBottom: '8px',
      padding: '0 12px',
    }}>
      <div style={{
        maxWidth: '80%',
        padding: '8px 12px',
        borderRadius: '12px',
        backgroundColor: isUser ? '#3b82f6' : '#374151',
        color: '#f3f4f6',
        fontFamily: isUser ? 'system-ui, sans-serif' : 'monospace',
        fontSize: '14px',
        lineHeight: '1.5',
        whiteSpace: 'pre-wrap',
        wordBreak: 'break-word',
      }}>
        {message.text}
      </div>
    </div>
  );
}
