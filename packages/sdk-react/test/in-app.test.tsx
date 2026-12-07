import type { InAppMessage, Ket } from "@ket/js";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { KetInAppHost, KetProvider, useInbox } from "../src/index.tsx";

afterEach(cleanup);

const msg = (kind: string, id = "iam_1") =>
  ({
    id,
    key: kind,
    version: 1,
    kind,
    priority: 50,
    delayMs: 0,
    trigger: { manual: true },
    content: { title: "Hi" },
  }) as InAppMessage;

const fakeKet = (inbox: InAppMessage[] = []) => {
  type Cb = (m: InAppMessage) => boolean | void;
  const cbs: Cb[] = [];
  const ket = {
    appUserId: "u_1",
    messages: {
      onMessage: vi.fn((cb: Cb) => {
        cbs.push(cb);
        return () => cbs.splice(cbs.indexOf(cb), 1);
      }),
      shown: vi.fn(),
      clicked: vi.fn(),
      dismissed: vi.fn(),
      open: vi.fn(async () => true),
      inbox: vi.fn(async () => inbox),
    },
  } as unknown as Ket;
  return { ket, fire: (m: InAppMessage) => cbs.map((cb) => cb(m)) };
};

test("KetInAppHost: render draws a message and reports it; without render Ket renders all but custom", async () => {
  const { ket, fire } = fakeKet();
  const { rerender } = render(
    <KetProvider client={ket}>
      <KetInAppHost
        render={(m, a) =>
          m.kind === "custom" ? (
            <button type="button" onClick={() => a.click(0)}>
              {String(m.content.title)}
            </button>
          ) : null
        }
      />
    </KetProvider>,
  );
  // Ket's own renderer keeps the modal
  expect(fire(msg("modal"))).toEqual([undefined]);
  let out: unknown[] = [];
  act(() => {
    out = fire(msg("custom", "iam_2"));
  });
  expect(out).toEqual([false]);
  await vi.waitFor(() => expect(ket.messages.shown).toHaveBeenCalledWith("iam_2"));
  fireEvent.click(screen.getByRole("button", { name: "Hi" }));
  expect(ket.messages.clicked).toHaveBeenCalledWith("iam_2", 0);
  expect(screen.queryByRole("button", { name: "Hi" })).toBeNull();

  rerender(
    <KetProvider client={ket}>
      <KetInAppHost />
    </KetProvider>,
  );
  expect(fire(msg("custom", "iam_3"))).toEqual([false]);
  expect(fire(msg("banner"))).toEqual([undefined]);
});

let inbox: ReturnType<typeof useInbox> | undefined;
function Inbox() {
  inbox = useInbox();
  return (
    <ul>
      {inbox.messages.map((m) => (
        <li key={m.id}>{m.key}</li>
      ))}
    </ul>
  );
}

test("useInbox loads the inbox, opens and dismisses entries", async () => {
  const { ket } = fakeKet([msg("banner", "iam_1"), msg("modal", "iam_2")]);
  render(
    <KetProvider client={ket}>
      <Inbox />
    </KetProvider>,
  );
  await vi.waitFor(() => expect(screen.getAllByRole("listitem")).toHaveLength(2));
  expect(inbox?.loading).toBe(false);
  await act(async () => {
    await inbox?.open(inbox.messages[0]);
  });
  expect(ket.messages.open).toHaveBeenCalledWith(expect.objectContaining({ id: "iam_1" }));
  act(() => inbox?.dismiss(inbox.messages[1]));
  expect(ket.messages.dismissed).toHaveBeenCalledWith("iam_2");
  expect(screen.getAllByRole("listitem")).toHaveLength(1);
});
