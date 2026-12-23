import { createTrigger, Property, TriggerStrategy } from "@activepieces/pieces-framework";
import { type Auth, connection, ketAuth, sender } from "./client";
import {
  type HookSetting,
  KetError,
  listHooks,
  output,
  type Registration,
  register,
  registerTest,
  sendTest,
  slugFor,
  unregister,
  verify,
} from "./external-script.gen";

const STORE_KEY = "ket_script";

interface Settings {
  hook: string;
  name?: string;
  durable?: boolean;
  cron?: string;
  timezone?: string;
  outputs?: string;
  integration?: string;
  timeout?: number;
  fullPii?: boolean;
}

/** The script of a flow. `/test` is the address of the builder while it waits for a sample. */
function registration(
  flowId: string,
  webhookUrl: string,
  p: Settings,
): Registration & { test: boolean } {
  const test = webhookUrl.endsWith("/test");
  const hook: HookSetting = {
    hook: p.hook,
    key: p.name,
    durable: p.durable,
    cron: p.cron,
    timezone: p.timezone,
    nodeName: p.name,
    nodeOutputs: p.outputs,
  };
  const reply = p.hook.startsWith("journeys.node");
  return {
    kind: "activepieces",
    slug: slugFor("activepieces", webhookUrl.replace(/\/test$/, "")) + (test ? "-test" : ""),
    name: `Activepieces: flow ${flowId}${test ? " (test)" : ""}`,
    integration: p.integration || "activepieces",
    baseUrl: new URL(webhookUrl).origin,
    // Ket adds /sync to wait for an answer, which only the draft address has
    target: { url: test && reply ? webhookUrl.replace(/\/test$/, "/draft") : webhookUrl },
    hooks: [hook],
    timeoutMs: p.timeout,
    fullPii: p.fullPii,
    test,
  };
}

export const hookFired = createTrigger({
  auth: ketAuth,
  name: "hook_fired",
  displayName: "Hook Fired",
  description:
    "Starts the flow when a hook of Ket fires: an event, a schedule, a new crash and more",
  type: TriggerStrategy.WEBHOOK,
  props: {
    hook: Property.Dropdown({
      auth: ketAuth,
      displayName: "Hook",
      required: true,
      refreshers: [],
      options: async ({ auth }) => {
        if (!auth) return { disabled: true, options: [], placeholder: "Connect Ket first" };
        const c = connection(auth as Auth);
        try {
          return { options: await listHooks(sender(c), c) };
        } catch (error) {
          return { disabled: true, options: [], placeholder: (error as Error).message };
        }
      },
    }),
    name: Property.ShortText({
      displayName: "Name",
      description:
        "The event, schedule, job, webhook, cohort, flag or journey node the hook is about, for example order_paid. Leave it empty for hooks without a name.",
      required: false,
    }),
    durable: Property.Checkbox({
      displayName: "Retry Until Accepted",
      description:
        "Ket queues the call and retries it while Activepieces is down. Off: one attempt.",
      required: false,
      defaultValue: true,
    }),
    cron: Property.ShortText({
      displayName: "Cron Expression",
      description: "Only for schedules.cron, for example 0 3 * * *",
      required: false,
    }),
    timezone: Property.ShortText({
      displayName: "Timezone",
      description: "Only for schedules.cron, for example Europe/Rome. Default: UTC.",
      required: false,
    }),
    outputs: Property.ShortText({
      displayName: "Outputs",
      description:
        'Only for journeys.node: the names of its outputs, separated by commas. End the flow with Return Response and a JSON body such as { "port": "next", "data": {} }.',
      required: false,
    }),
    integration: Property.ShortText({
      displayName: "Integration Name",
      description:
        "The Activepieces integration in Ket that holds this server's address and signing secret. The trigger adds it when it does not exist.",
      required: false,
      defaultValue: "activepieces",
    }),
    timeout: Property.Number({
      displayName: "Timeout (Ms)",
      description: "How long Ket waits for the answer",
      required: false,
      defaultValue: 10_000,
    }),
    maxAge: Property.Number({
      displayName: "Maximum Age (Seconds)",
      description:
        "Refuse requests signed longer ago than this. 0 accepts any age, for a server whose queue is often behind.",
      required: false,
      defaultValue: 300,
    }),
    fullPii: Property.Checkbox({
      displayName: "Include Personal Data",
      description:
        "Send emails, names and other personal data instead of ‹pii›. The API key needs the permission scripts:grant.",
      required: false,
      defaultValue: false,
    }),
  },
  sampleData: {
    invocation_id: "inv_01h455vb4pex5vsknk084sn02q",
    attempt: 1,
    hook: "events.trigger.background:order_paid",
    org: "org_01h455vb4pex5vsknk084sn02q",
    project: "prj_01h455vb4pex5vsknk084sn02q",
    env: "env_01h455vb4pex5vsknk084sn02q",
    script: { slug: "activepieces-1a2b3c4d5e6f", version: 1 },
    trigger_id: "01h455vb4pex5vsknk084sn02q",
    delivery_id: "inv_01h455vb4pex5vsknk084sn02r",
    test: true,
    ctx: {
      event: { name: "order_paid", props: { total: 42 } },
      user: { id: "usr_01h455vb4pex5vsknk084sn02q", appId: "user_42" },
    },
    ctx_truncated: false,
    ctx_url: null,
  },
  async onEnable(context) {
    const c = connection(context.auth);
    const send = sender(c);
    const r = registration(context.flows.current.id, context.webhookUrl, context.propsValue);
    if (r.test) {
      // never deployed: the builder gets one sample, real events do not reach it
      const { scriptId, versionId } = await registerTest(send, c, r);
      await context.store.put(STORE_KEY, scriptId);
      await sendTest(send, c, r, versionId, false);
      return;
    }
    const { scriptId, notes } = await register(send, c, r);
    await context.store.put(STORE_KEY, scriptId);
    for (const note of notes) console.warn(`Ket: ${note}.`);
  },
  async onDisable(context) {
    const scriptId = await context.store.get<string>(STORE_KEY);
    if (!scriptId) return;
    const c = connection(context.auth);
    await unregister(sender(c), c, scriptId);
    await context.store.delete(STORE_KEY);
  },
  async run(context) {
    const { headers, rawBody } = context.payload;
    if (typeof rawBody !== "string" && !Buffer.isBuffer(rawBody)) {
      throw new KetError("Activepieces passed no raw body, so the signature cannot be checked.");
    }
    const c = connection(context.auth);
    const hook = verify(headers, rawBody, c.signingSecret, context.propsValue.maxAge ?? 300);
    const get = async (url: string) => {
      const res = await fetch(url, { signal: AbortSignal.timeout(5000) });
      return res.ok ? res.json() : null;
    };
    return [await output(hook, get)];
  },
});
