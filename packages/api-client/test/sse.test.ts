import assert from "node:assert/strict";
import { test } from "node:test";
import { formatSse, parseSse } from "../src/sse.ts";

const stream = (...chunks: string[]) => {
  const enc = new TextEncoder();
  return new ReadableStream<Uint8Array>({
    start(c) {
      for (const ch of chunks) c.enqueue(enc.encode(ch));
      c.close();
    },
  });
};

const all = async (s: ReadableStream<Uint8Array>) => {
  const out = [];
  for await (const m of parseSse(s)) out.push(m);
  return out;
};

test("events split across chunks, CRLF and CR line ends, multi-line data, comments", async () => {
  const got = await all(
    stream(
      "event: a\r",
      "\ndata: x\r\ndata: y\r\n\r\n",
      ": heartbeat\n\n",
      "data:no-space\r\rid: 7\nretry: 50\ndata: z\n\n",
    ),
  );
  assert.deepEqual(got, [
    { event: "a", data: "x\ny", id: null, retry: null },
    { event: "message", data: "no-space", id: null, retry: null },
    { event: "message", data: "z", id: "7", retry: 50 },
  ]);
});

test("an event without data and an unterminated last event are not dispatched", async () => {
  assert.deepEqual(await all(stream("event: only\n\ndata: cut")), []);
});

test("formatSse writes what parseSse reads", async () => {
  const text = formatSse("rows", { a: "multi\nline" }, "3") + formatSse("note", "two\nlines");
  assert.deepEqual(await all(stream(text)), [
    { event: "rows", data: '{"a":"multi\\nline"}', id: "3", retry: null },
    { event: "note", data: "two\nlines", id: "3", retry: null },
  ]);
});
