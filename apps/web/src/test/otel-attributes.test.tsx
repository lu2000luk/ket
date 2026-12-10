// Span and log attributes (owner feedback 2026-12-05): JSON strings (also escaped) open as a tree, multi-line strings
// as an unescaped block with a copy button, the rest inline; and the logs empty state's "Copy prompt" for an AI
// coding agent with this instance's OTLP endpoint.
import { render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { AttributeList, attributeKind, attributeValue } from "@/components/otel/attributes";
import { otelSetupPrompt } from "@/components/otel/parts";
import { t } from "@/lib/i18n";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

function mockClipboard() {
  const writeText = vi.fn(async () => {});
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });
  return writeText;
}

const SQL = "SELECT id, email\nFROM users\nWHERE id = $1";

describe("attribute values", () => {
  it("parses JSON strings, unwraps double-encoded ones and keeps the rest", () => {
    expect(attributeValue('{"a":1}')).toEqual({ a: 1 });
    expect(attributeValue(JSON.stringify('{"a":[1,2]}'))).toEqual({ a: [1, 2] });
    // a quoted string that holds no JSON keeps its quotes
    expect(attributeValue('"plain"')).toBe('"plain"');
    expect(attributeValue("{not json")).toBe("{not json");
    expect(attributeKind({ a: 1 })).toBe("json");
    expect(attributeKind({})).toBe("inline");
    expect(attributeKind(SQL)).toBe("block");
    expect(attributeKind("x".repeat(81))).toBe("block");
    expect(attributeKind("GET")).toBe("inline");
    expect(attributeKind(42)).toBe("inline");
  });

  it("renders a tree, a copyable block and inline values", async () => {
    const user = userEvent.setup();
    const writeText = mockClipboard();
    render(
      <AttributeList
        label="Attributes"
        attributes={{
          "db.query.text": SQL,
          "http.request.body": JSON.stringify(JSON.stringify({ user: { id: 7 } })),
          "http.method": "GET",
          "http.status_code": 200,
        }}
      />,
    );
    const list = screen.getByLabelText("Attributes");
    // the SQL keeps its line breaks, unescaped
    const block = list.querySelector("pre");
    expect(block?.textContent).toBe(SQL);
    expect(within(list).getByRole("tree", { name: "http.request.body" })).toBeTruthy();
    expect(within(list).getByText("GET")).toBeTruthy();
    expect(within(list).getByText("200")).toBeTruthy();
    await user.click(within(list).getByRole("button", { name: "Copy db.query.text" }));
    expect(writeText).toHaveBeenCalledWith(SQL);
  });

  it("shows a dash for no attributes", () => {
    render(<AttributeList label="Attributes" attributes={{}} />);
    expect(screen.getByText("—")).toBeTruthy();
  });
});

describe("OpenTelemetry setup prompt", () => {
  it("names the endpoint, signal paths, auth header and a service name", () => {
    const p = otelSetupPrompt("https://ket.example.com", "shop", "staging");
    expect(p).toContain("https://ket.example.com/otlp/v1/traces");
    expect(p).toContain("https://ket.example.com/otlp/v1/logs");
    expect(p).toContain("https://ket.example.com/otlp/v1/metrics");
    expect(p).toContain("Authorization: Bearer <KET_KEY>");
    expect(p).toContain('"shop-api"');
    expect(p).toContain('deployment.environment.name="staging"');
  });

  it("copies it from the logs empty state", async () => {
    const m = me({
      orgs: [org("acme", [project("app", [env("production", "production")], ["analytics:read"])])],
    });
    const api = mockApi({
      requests: signedIn(m),
      ops: { "otel_logs.search": () => ({ logs: [], next: null }) },
    });
    const r = renderRoute("/acme/app/production/logs", { api });
    // after the render: its user-event setup installs a clipboard stub of its own
    const writeText = mockClipboard();
    await r.user.click(await r.findByRole("button", { name: t("otel.copy_prompt") }));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(1));
    const prompt = String((writeText.mock.calls[0] as unknown[])[0]);
    expect(prompt).toContain(`${window.location.origin}/otlp/v1/logs`);
    expect(prompt).toContain('deployment.environment.name="production"');
    expect(await r.findByText(t("otel.prompt_copied"))).toBeTruthy();
  });
});

describe("logs resource filter", () => {
  it("keeps the read on Ket's own logs while ?res= is set, even with a federated source picked", async () => {
    const m = me({
      orgs: [org("acme", [project("app", [env("production", "production")], ["analytics:read"])])],
    });
    const src = (name: string, type: "local" | "integration") => ({
      name,
      type,
      kind: type === "local" ? "ket" : "loki",
      signals: ["logs"],
      status: "ok",
      error: null,
      integration_id: null,
      importable: false,
    });
    const api = mockApi({
      requests: signedIn(m),
      ops: {
        "obs.sources": () => ({ sources: [src("local", "local"), src("loki", "integration")] }),
        "otel_logs.search": () => ({ logs: [], next: null }),
        "obs.query": () => ({ result: { logs: [] }, sources: [] }),
      },
    });
    const r = renderRoute("/acme/app/production/logs?sources=loki&res=ket.krm.monitor%3Dkrm_1", {
      api,
    });
    expect(await r.findByText("ket.krm.monitor=krm_1")).toBeTruthy();
    await waitFor(() =>
      expect(
        api.calls.some(
          (c) =>
            c.name === "otel_logs.search" &&
            JSON.stringify((c.input as { resource?: unknown }).resource) ===
              JSON.stringify([{ key: "ket.krm.monitor", value: "krm_1" }]),
        ),
      ).toBe(true),
    );
    expect(api.calls.some((c) => c.name === "obs.query")).toBe(false);
  });
});
