import { describe, test, expect } from 'vitest';
import { NdjsonParser } from '../src/main/agent-bridge';

describe('NdjsonParser', () => {
  test('buffers partial lines and emits complete JSON', () => {
    const parser = new NdjsonParser();
    const results: any[] = [];
    parser.on('line', (obj) => results.push(obj));

    const full = '{"type":"ready","model":"test","base_url":"http://x"}\n';
    parser.feed(full.slice(0, 20));
    expect(results).toHaveLength(0);
    parser.feed(full.slice(20));
    expect(results).toHaveLength(1);
    expect(results[0].type).toBe('ready');
  });

  test('handles multiple lines in one chunk', () => {
    const parser = new NdjsonParser();
    const results: any[] = [];
    parser.on('line', (obj) => results.push(obj));

    parser.feed('{"type":"log","level":"info","message":"a"}\n{"type":"log","level":"info","message":"b"}\n');
    expect(results).toHaveLength(2);
  });

  test('ignores empty lines', () => {
    const parser = new NdjsonParser();
    const results: any[] = [];
    parser.on('line', (obj) => results.push(obj));

    parser.feed('\n\n{"type":"ready"}\n\n');
    expect(results).toHaveLength(1);
  });

  test('emits error on invalid JSON', () => {
    const parser = new NdjsonParser();
    const errors: any[] = [];
    parser.on('error', (e) => errors.push(e));

    parser.feed('not json\n');
    expect(errors).toHaveLength(1);
  });
});
