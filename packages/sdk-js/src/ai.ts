import type { Ket, KetPluginApi, Props } from "./types.ts";

/** `messageId` is the `ket-message-id` of the proxy response, or one the app minted and sent. */
export interface AIMessageIds {
  messageId: string;
  conversationId: string;
}

/** One rendered assistant message; each call sends one `$ai_interaction` event (04 §13.2). */
export interface AIMessage {
  /** Abandon is measured from stream end; without these, from when `observe` starts. */
  streamStarted(): void;
  streamEnded(): void;
  /** `chars`: how many characters were copied (never the text). */
  copied(o?: { chars?: number }): void;
  regenerated(): void;
  edited(): void;
  stopped(): void;
  shared(): void;
  thumbs(value: "up" | "down", o?: { comment?: string }): void;
  rate(value: number, o?: { comment?: string }): void;
  /** `value`: a configured sentiment option value (06 §3.6). */
  sentiment(value: string, o?: { comment?: string }): void;
  /** Captures copy, dwell (≥ 50 % visible) and abandon on `el`; returns a dispose (call on unmount). */
  observe(el: Element): () => void;
}

// shortcut: 04 §13.1 leaves "abandon within N s of stream end" open; 10 s until the estimator tunes it.
export const ABANDON_MS = 10_000;
const EVENT = "$ai_interaction";

// `ket.use` calls the plugin at once, so this is how the module gets the `$`-capable capture.
const apis = new WeakMap<Ket, KetPluginApi | undefined>();
const apiOf = (ket: Ket) => {
  if (!apis.has(ket)) {
    let a: KetPluginApi | undefined;
    ket.use((x) => {
      a = x;
    });
    apis.set(ket, a);
  }
  return apis.get(ket);
};

/** Binds one assistant message. Events follow the client's consent: none after `optOut()`. */
export function message(ket: Ket, { messageId, conversationId }: AIMessageIds): AIMessage {
  const api = apiOf(ket);
  let streaming = false;
  let endAt: number | undefined;
  let acted = false;
  const send = (signal: string, p?: Props) =>
    api?.capture(EVENT, {
      $ai_message_id: messageId,
      $ai_conversation_id: conversationId,
      signal,
      ...p,
    });
  const act = (signal: string, p?: Props) => {
    acted = true;
    send(signal, p);
  };
  const withComment = (value: unknown, o?: { comment?: string }) =>
    o?.comment ? { value, comment: o.comment } : { value };
  const abandon = () => {
    const ms = endAt === undefined ? -1 : Date.now() - endAt;
    if (acted || ms < 0 || ms > ABANDON_MS) return;
    acted = true;
    send("abandon", { ms_after_end: ms });
  };

  return {
    streamStarted() {
      streaming = true;
      endAt = undefined;
    },
    streamEnded() {
      streaming = false;
      endAt = Date.now();
    },
    copied: (o) => act("copy", o?.chars === undefined ? {} : { chars: o.chars }),
    regenerated: () => act("regenerate"),
    edited: () => act("edit"),
    stopped: () => act("stop"),
    shared: () => act("share"),
    thumbs: (v, o) => act("thumbs", withComment(v, o)),
    rate: (v, o) => act("rating", withComment(v, o)),
    sentiment: (v, o) => act("sentiment", withComment(v, o)),
    observe(el) {
      if (!streaming && endAt === undefined) endAt = Date.now();
      let inView = false;
      let since: number | undefined;
      let dwell = 0;
      const pause = () => {
        if (since !== undefined) dwell += Date.now() - since;
        since = undefined;
      };
      const resume = () => {
        if (inView && !document.hidden && since === undefined) since = Date.now();
      };
      const flushDwell = () => {
        pause();
        if (dwell > 0) send("dwell", { ms: dwell });
        dwell = 0;
      };
      const onCopy = () => act("copy", { chars: String(document.getSelection() ?? "").length });
      const onVisible = () => !document.hidden && resume();
      const io =
        typeof IntersectionObserver === "undefined"
          ? undefined
          : new IntersectionObserver(
              (es) => {
                for (const e of es) inView = e.intersectionRatio >= 0.5;
                if (inView) resume();
                else pause();
              },
              { threshold: 0.5 },
            );
      io?.observe(el);
      el.addEventListener("copy", onCopy);
      document.addEventListener("visibilitychange", onVisible);
      // Runs before the core flushes on page hide, so these go out in the same send.
      const offHide = api?.onHide(() => {
        flushDwell();
        abandon();
      });
      let done = false;
      return () => {
        if (done) return;
        done = true;
        io?.disconnect();
        el.removeEventListener("copy", onCopy);
        document.removeEventListener("visibilitychange", onVisible);
        offHide?.();
        flushDwell();
        abandon();
      };
    },
  };
}
