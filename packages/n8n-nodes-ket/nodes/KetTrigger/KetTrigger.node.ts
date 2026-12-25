import {
  type IDataObject,
  type IHookFunctions,
  type IHttpRequestMethods,
  type ILoadOptionsFunctions,
  type INode,
  type INodePropertyOptions,
  type INodeType,
  type INodeTypeDescription,
  type IWebhookFunctions,
  type IWebhookResponseData,
  type JsonObject,
  NodeApiError,
  NodeConnectionTypes,
  NodeOperationError,
} from "n8n-workflow";
import {
  type Credentials,
  exists,
  type HookSetting,
  KetError,
  listHooks,
  output,
  type Registration,
  register,
  registerTest,
  type Send,
  sendTest,
  slugFor,
  unregister,
  verify,
} from "./external-script.gen";

/** `<base>/webhook/<path>`, or `/webhook-test/` while the editor listens. */
const WEBHOOK_URL = /^(.*?)\/webhook(?:-test)?\/(.+)$/;

function sender(ctx: IHookFunctions | ILoadOptionsFunctions, url: string): Send {
  return async (method, path, body) => {
    const res = await ctx.helpers.httpRequestWithAuthentication.call(ctx, "ketApi", {
      method: method as IHttpRequestMethods,
      url: url.replace(/\/+$/, "") + path,
      body: body as IDataObject | undefined,
      json: true,
      timeout: 40_000,
      returnFullResponse: true,
      ignoreHttpStatusErrors: true,
    });
    return { status: res.statusCode as number, body: res.body as unknown };
  };
}

async function connect(ctx: IHookFunctions | ILoadOptionsFunctions) {
  const credentials = await ctx.getCredentials<Credentials & { url: string }>("ketApi");
  return { credentials, send: sender(ctx, credentials.url) };
}

/** Ket's own words for its refusals, n8n's for everything else. */
function nodeError(node: INode, error: unknown) {
  if (error instanceof NodeOperationError) return error;
  if (error instanceof KetError) return new NodeOperationError(node, error.message);
  return new NodeApiError(node, error as JsonObject, {
    message: "Ket did not answer. Check the Ket URL of the credential and that Ket runs.",
  });
}

function registration(ctx: IHookFunctions): Registration {
  const url = ctx.getNodeWebhookUrl("default") ?? "";
  const match = WEBHOOK_URL.exec(url);
  if (!match) {
    throw new NodeOperationError(
      ctx.getNode(),
      `Ket calls n8n at /webhook/, but this webhook's address is ${url}. Remove N8N_ENDPOINT_WEBHOOK, or use an external script with the kind HTTP workflow and a Webhook node.`,
    );
  }
  const workflow = ctx.getWorkflow();
  const options = ctx.getNodeParameter("options", {}) as {
    integration?: string;
    fullPii?: boolean;
    scriptName?: string;
    timeout?: number;
  };
  const hooks = ctx.getNodeParameter("hooks", {}) as { values?: HookSetting[] };
  return {
    kind: "n8n",
    slug: slugFor("n8n", ctx.getInstanceId(), String(workflow.id), ctx.getNode().id),
    name: options.scriptName || `n8n: ${workflow.name || workflow.id}`,
    integration: options.integration || "n8n",
    baseUrl: match[1],
    target: { path: match[2] },
    hooks: hooks.values ?? [],
    timeoutMs: options.timeout,
    fullPii: options.fullPii,
  };
}

export class KetTrigger implements INodeType {
  description: INodeTypeDescription = {
    displayName: "Ket Trigger",
    name: "ketTrigger",
    icon: { light: "file:../../icons/ket.svg", dark: "file:../../icons/ket.dark.svg" },
    group: ["trigger"],
    version: 1,
    subtitle:
      '={{ ($parameter["hooks"].values ?? []).map((h) => h.hook + (h.key ?? "")).join(", ") }}',
    description: "Starts the workflow when a hook of Ket fires",
    defaults: { name: "Ket Trigger" },
    inputs: [],
    outputs: [NodeConnectionTypes.Main],
    credentials: [{ name: "ketApi", required: true }],
    webhooks: [
      {
        name: "default",
        httpMethod: "POST",
        path: "webhook",
        // a journey node waits for the last node's first item
        responseMode:
          '={{ ($parameter["hooks"].values ?? []).some((h) => h.hook.startsWith("journeys.node")) ? "lastNode" : "onReceived" }}',
        responseData: "firstEntryJson",
      },
    ],
    properties: [
      {
        displayName:
          "If a test gets no request, the n8n log says why. Ket must reach n8n at the address in WEBHOOK_URL.",
        name: "testNotice",
        type: "notice",
        default: "",
      },
      {
        displayName:
          'The last node of the workflow answers a journey node: it must return one item such as { "port": "next", "data": {} }',
        name: "replyNotice",
        type: "notice",
        default: "",
        displayOptions: { show: { "/hooks.values[0].hook": ["journeys.node:"] } },
      },
      {
        displayName: "Hooks",
        name: "hooks",
        type: "fixedCollection",
        typeOptions: { multipleValues: true },
        placeholder: "Add Hook",
        default: { values: [{ hook: "events.trigger.background:", key: "" }] },
        required: true,
        options: [
          {
            displayName: "Hook",
            name: "values",
            values: [
              {
                displayName: "Hook Name or ID",
                name: "hook",
                type: "options",
                typeOptions: { loadOptionsMethod: "getHooks" },
                default: "events.trigger.background:",
                description:
                  'What starts the workflow. Choose from the list, or specify an ID using an <a href="https://docs.n8n.io/code/expressions/">expression</a>.',
              },
              {
                displayName: "Name",
                name: "key",
                type: "string",
                default: "",
                placeholder: "e.g. order_paid",
                description:
                  "The event, schedule, job, webhook, cohort, flag or journey node the hook is about",
                displayOptions: { show: { hook: [{ _cnd: { endsWith: ":" } }] } },
              },
              {
                displayName: "Node Name",
                name: "nodeName",
                type: "string",
                default: "",
                description: "What the journey builder of Ket shows",
                displayOptions: { show: { hook: ["journeys.node:"] } },
              },
              {
                displayName: "Outputs",
                name: "nodeOutputs",
                type: "string",
                default: "next",
                placeholder: "e.g. high, low",
                description: "Names of the node's outputs, separated by commas",
                displayOptions: { show: { hook: ["journeys.node:"] } },
              },
              {
                displayName: "Retry Until Accepted",
                name: "durable",
                type: "boolean",
                default: true,
                description:
                  "Whether Ket queues the call and retries it while n8n is down. Off: one attempt.",
                displayOptions: { show: { hook: [{ _cnd: { includes: ".background" } }] } },
              },
              {
                displayName: "Schedule (Cron)",
                name: "cron",
                type: "string",
                default: "0 3 * * *",
                displayOptions: { show: { hook: ["schedules.cron:"] } },
              },
              {
                displayName: "Timezone",
                name: "timezone",
                type: "string",
                default: "",
                placeholder: "e.g. Europe/Rome",
                description: "Default: UTC",
                displayOptions: { show: { hook: ["schedules.cron:"] } },
              },
            ],
          },
        ],
      },
      {
        displayName: "Options",
        name: "options",
        type: "collection",
        placeholder: "Add Option",
        default: {},
        options: [
          {
            displayName: "Fetch Full Context",
            name: "fullContext",
            type: "boolean",
            default: true,
            description:
              "Whether to read the whole context from Ket when it was too large for the request",
          },
          {
            displayName: "Include Personal Data",
            name: "fullPii",
            type: "boolean",
            default: false,
            description:
              "Whether to send emails, names and other personal data instead of ‹pii›. The API key needs the permission scripts:grant.",
          },
          {
            displayName: "Integration Name",
            name: "integration",
            type: "string",
            default: "n8n",
            description:
              "The n8n integration in Ket that holds this server's address and signing secret. The trigger adds it when it does not exist.",
          },
          {
            displayName: "Maximum Age (Seconds)",
            name: "maxAge",
            type: "number",
            typeOptions: { minValue: 0 },
            default: 300,
            description: "Refuse requests signed longer ago than this. 0 accepts any age.",
          },
          {
            displayName: "Script Name",
            name: "scriptName",
            type: "string",
            default: "",
            description: "How Ket's Scripts page calls the trigger. Default: the workflow's name.",
          },
          {
            displayName: "Timeout (Ms)",
            name: "timeout",
            type: "number",
            typeOptions: { minValue: 100 },
            default: 10_000,
            description: "How long Ket waits for the answer",
          },
        ],
      },
    ],
  };

  methods = {
    loadOptions: {
      async getHooks(this: ILoadOptionsFunctions): Promise<INodePropertyOptions[]> {
        try {
          const { credentials, send } = await connect(this);
          const hooks = await listHooks(send, credentials);
          return hooks.map((h) => ({ name: h.label, value: h.value, description: h.description }));
        } catch (error) {
          throw nodeError(this.getNode(), error);
        }
      },
    },
  };

  webhookMethods = {
    default: {
      async checkExists(this: IHookFunctions): Promise<boolean> {
        const state = this.getWorkflowStaticData("node");
        if (this.getMode() === "manual" || typeof state.scriptId !== "string") return false;
        try {
          const { credentials, send } = await connect(this);
          const same = state.settings === JSON.stringify(registration(this));
          return same && (await exists(send, credentials, state.scriptId));
        } catch (error) {
          throw nodeError(this.getNode(), error);
        }
      },

      async create(this: IHookFunctions): Promise<boolean> {
        const state = this.getWorkflowStaticData("node");
        try {
          const { credentials, send } = await connect(this);
          const wanted = registration(this);
          const warn = (notes: string[]) => {
            for (const n of notes) this.logger.warn(`Ket Trigger of ${wanted.name}: ${n}.`);
          };
          if (this.getMode() === "manual") {
            // the editor listens for one request: a copy of the script, never deployed, sends it a sample
            const test = { ...wanted, slug: `${wanted.slug}-test`, name: `${wanted.name} (test)` };
            const { scriptId, versionId, notes } = await registerTest(send, credentials, test);
            state.testScriptId = scriptId;
            warn(notes);
            // n8n accepts the call only once this method has returned
            sendTest(send, credentials, test, versionId, true).catch((error: Error) =>
              this.logger.error(`Ket Trigger: ${error.message}`),
            );
            return true;
          }
          const { scriptId, notes } = await register(send, credentials, wanted);
          state.scriptId = scriptId;
          state.settings = JSON.stringify(wanted);
          warn(notes);
          return true;
        } catch (error) {
          throw nodeError(this.getNode(), error);
        }
      },

      async delete(this: IHookFunctions): Promise<boolean> {
        const state = this.getWorkflowStaticData("node");
        const key = this.getMode() === "manual" ? "testScriptId" : "scriptId";
        const id = state[key];
        if (typeof id !== "string") return true;
        try {
          const { credentials, send } = await connect(this);
          await unregister(send, credentials, id);
        } catch (error) {
          throw nodeError(this.getNode(), error);
        }
        delete state[key];
        if (key === "scriptId") delete state.settings;
        return true;
      },
    },
  };

  async webhook(this: IWebhookFunctions): Promise<IWebhookResponseData> {
    const credentials = await this.getCredentials<Credentials>("ketApi");
    const options = this.getNodeParameter("options", {}) as {
      fullContext?: boolean;
      maxAge?: number;
    };
    const request = this.getRequestObject();
    try {
      const hook = verify(
        this.getHeaderData() as IDataObject,
        request.rawBody,
        credentials.signingSecret,
        options.maxAge ?? 300,
      );
      const get =
        options.fullContext === false
          ? null
          : (url: string) => this.helpers.httpRequest({ url, json: true, timeout: 5000 });
      const data = await output(hook, get);
      return { workflowData: [this.helpers.returnJsonArray(data as IDataObject)] };
    } catch (error) {
      if (!(error instanceof KetError)) throw new NodeApiError(this.getNode(), error as JsonObject);
      // Ket shows this text on the invocation
      this.getResponseObject().status(401).json({ message: error.message });
      return { noWebhookResponse: true };
    }
  }
}
