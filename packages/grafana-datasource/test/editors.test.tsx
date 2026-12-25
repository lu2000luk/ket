import * as grafana from "@grafana/data";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import * as React from "react";
import { afterEach, expect, it, vi } from "vitest";
import { ConfigEditor } from "../src/ConfigEditor.tsx";
import { KetDataSource } from "../src/datasource.ts";
import { QueryEditor } from "../src/QueryEditor.tsx";
import type { KetQuery } from "../src/types.ts";

const { resources, answers } = grafana as unknown as typeof import("./grafana.tsx");

afterEach(() => {
  cleanup();
  for (const k of Object.keys(answers)) delete answers[k];
  resources.length = 0;
});

type State = { query: KetQuery; runs: ReturnType<typeof vi.fn<() => void>> };

function Host({ state, datasource }: { state: State; datasource: KetDataSource }) {
  const [query, setQuery] = React.useState(state.query);
  state.query = query;
  return (
    <QueryEditor
      datasource={datasource}
      query={query}
      onChange={setQuery}
      onRunQuery={state.runs}
    />
  );
}

function edit(initial: Partial<KetQuery>) {
  const state: State = { query: { refId: "A", ...initial }, runs: vi.fn<() => void>() };
  const datasource = new KetDataSource({ uid: "u", type: "t", name: "Ket", jsonData: {} });
  render(<Host state={state} datasource={datasource} />);
  return state;
}

const orders = {
  id: "ins_1",
  name: "Orders",
  kind: "sql",
  params: [{ name: "plan", type: "String", default: "pro" }],
};

it("picks an insight, then asks for its parameters", async () => {
  answers.insights = [orders];
  const s = edit({ params: { old: "x" } });
  fireEvent.change(screen.getByLabelText("Insight"), { target: { value: "ord" } });
  fireEvent.click(await screen.findByText("Orders"));
  expect(s.query).toMatchObject({ insightId: "ins_1", insightName: "Orders", params: undefined });
  expect(s.runs).toHaveBeenCalledOnce();

  const plan = await screen.findByLabelText("plan");
  expect(plan.getAttribute("placeholder")).toBe("pro");
  fireEvent.change(plan, { target: { value: "$plan" } });
  expect(s.query.params).toEqual({ plan: "$plan" });
});

it("shows the parameters of a saved query, and why insights cannot be listed", async () => {
  answers.insights = [orders];
  edit({ insightId: "ins_1", insightName: "Orders" });
  await screen.findByLabelText("plan");
  expect(resources).toEqual([{ path: "insights", params: { q: "Orders" } }]);

  cleanup();
  answers.insights = Object.assign(new Error("Bad Gateway"), { data: { message: "invalid key" } });
  edit({ insightId: "ins_1", insightName: "Orders" });
  await waitFor(() => expect(screen.getByRole("alert").textContent).toContain("invalid key"));
});

it("offers an input per parameter KetQL declares, and runs on blur when the text changed", () => {
  answers.schema = { views: [], properties: [] };
  const s = edit({ queryType: "ketql", ketql: "SELECT 1" });
  const editor = screen.getByLabelText("KetQL") as HTMLTextAreaElement;
  fireEvent.blur(editor);
  expect(s.runs).not.toHaveBeenCalled();
  editor.value = "SELECT {plan:String}";
  fireEvent.blur(editor);
  expect(s.runs).toHaveBeenCalledOnce();
  expect(screen.getByLabelText("plan").getAttribute("placeholder")).toBe("$plan");
});

it("edits annotation filters", () => {
  const s = edit({ queryType: "annotations" });
  fireEvent.change(screen.getByLabelText("Limit"), { target: { value: "50" } });
  fireEvent.change(screen.getByLabelText("Text"), { target: { value: "launch" } });
  fireEvent.click(screen.getByLabelText("Include Ket dashboards and insights"));
  expect(s.query).toMatchObject({ limit: 50, search: "launch", allScopes: true });
});

it("saves the connection, and resets a stored key", () => {
  const onOptionsChange = vi.fn();
  const options = {
    url: "",
    readOnly: false,
    jsonData: {},
    secureJsonFields: {},
  };
  render(<ConfigEditor options={options} onOptionsChange={onOptionsChange} />);
  const change = (label: string, value: string) =>
    fireEvent.change(screen.getByLabelText(label), { target: { value } });
  change("Ket URL", "https://ket.example.com");
  change("API key", "ket_sk_1");
  change("Environment ID", "env_1");
  change("Timeout", "30");
  expect(onOptionsChange.mock.calls.map(([o]) => o)).toMatchObject([
    { url: "https://ket.example.com" },
    { secureJsonData: { apiKey: "ket_sk_1" } },
    { jsonData: { envId: "env_1" } },
    { jsonData: { timeout: 30 } },
  ]);

  cleanup();
  render(
    <ConfigEditor
      options={{ ...options, secureJsonFields: { apiKey: true } }}
      onOptionsChange={onOptionsChange}
    />,
  );
  fireEvent.click(screen.getByText("Reset"));
  expect(onOptionsChange.mock.lastCall?.[0]).toMatchObject({
    secureJsonFields: { apiKey: false },
    secureJsonData: { apiKey: "" },
  });
});
