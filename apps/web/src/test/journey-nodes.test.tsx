// Custom journey nodes (05 §11.1.1): the schema-generated settings form (literals by type, bindings from variable
// chips) and the test-run execution view.
import { fireEvent, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import {
  bindingVariables,
  CustomNodeForm,
  isBinding,
  type JsonSchema,
  type Settings,
} from "@/components/journeys/custom-node-form";
import { ExecutionView } from "@/components/journeys/execution-view";

const input: JsonSchema = {
  type: "object",
  properties: {
    threshold: { type: "integer", title: "Threshold", default: 50 },
    plan: { type: "string", title: "Plan" },
    notify: { type: "boolean", title: "Notify" },
    weights: { type: "object", title: "Weights" },
  },
  required: ["plan"],
};

function Harness({ onValue }: { onValue: (v: Settings) => void }) {
  const [v, setV] = useState<Settings>({});
  return (
    <CustomNodeForm
      def={{ input }}
      value={v}
      variables={bindingVariables([{ id: "n2", output: { properties: { score: {} } } }])}
      errors={{ plan: "plan is required" }}
      onChange={(next) => {
        setV(next);
        onValue(next);
      }}
    />
  );
}

describe("CustomNodeForm", () => {
  it("edits literals by type and drops cleared fields", async () => {
    let last: Settings = {};
    render(<Harness onValue={(v) => (last = v)} />);
    await userEvent.type(screen.getByLabelText(/Threshold/), "70");
    expect(last).toEqual({ threshold: 70 });
    await userEvent.type(screen.getByLabelText(/Plan/), "pro");
    await userEvent.click(screen.getByRole("switch"));
    expect(last).toEqual({ threshold: 70, plan: "pro", notify: true });
    await userEvent.clear(screen.getByLabelText(/Threshold/));
    expect(last).toEqual({ plan: "pro", notify: true });
    const weights = screen.getByLabelText(/Weights/);
    fireEvent.change(weights, { target: { value: '{"a": 1}' } });
    fireEvent.blur(weights);
    expect(last.weights).toEqual({ a: 1 });
    expect(screen.getByRole("alert").textContent).toBe("plan is required");
  });

  it("binds a field from variable chips, including earlier nodes' outputs", async () => {
    let last: Settings = {};
    render(<Harness onValue={(v) => (last = v)} />);
    const binds = screen.getAllByRole("button", { name: "Bind" });
    await userEvent.click(binds[1]);
    await userEvent.click(screen.getByRole("button", { name: "Insert nodes.n2.output.score" }));
    expect(last).toEqual({ plan: "{{ nodes.n2.output.score }}" });
    expect(isBinding(last.plan)).toBe(true);
    expect(isBinding("pro")).toBe(false);
  });

  it("says when a node has no settings", () => {
    render(<CustomNodeForm def={{ input: { type: "object" } }} value={{}} onChange={() => {}} />);
    expect(screen.getByText("This node has no settings.")).toBeTruthy();
  });
});

describe("ExecutionView", () => {
  it("lists node runs with port, status, duration and the custom node's data", async () => {
    render(
      <ExecutionView
        names={{ custom: "Lead score" }}
        trace={[
          { node: "n1", type: "trigger", port: "next", status: "ok", duration_ms: 0 },
          {
            node: "n2",
            type: "custom",
            port: "hot",
            status: "ok",
            duration_ms: 12,
            input: { plan: "pro" },
            data: { score: 91 },
          },
          {
            node: "n3",
            type: "custom",
            port: "error",
            status: "error",
            error: "timeout: 5000 ms",
            attempt: 3,
          },
        ]}
      />,
    );
    const items = screen.getAllByRole("listitem");
    expect(items).toHaveLength(3);
    expect(items[1].textContent).toContain("Port hot");
    expect(items[1].textContent).toContain("12 ms");
    expect(items[2].textContent).toContain("Attempt 3");
    await userEvent.click(screen.getAllByRole("button")[0]);
    expect(screen.getByRole("tree", { name: "Output" })).toBeTruthy();
  });

  it("is empty without runs", () => {
    render(<ExecutionView trace={[]} />);
    expect(screen.getByText("No node has run yet.")).toBeTruthy();
  });
});
