// The actions of the n8n node and the Activepieces piece (12 §5.5). generate.mjs turns them into both packages and
// checks every operation, path parameter and body field against server/priv/openapi/ket.json.
//   id: the Op; body: constant parts of the request body
//   field `at`: where the value goes: "path.<param>", "query.<name>" or "body.<path>"
//   field `type`: string | text | number | boolean | json | dateTime | a list of [value, label] | { load: <key of `loads`> }
//   a field without `required` is optional and sent only when set

/** Dropdowns filled from Ket: the list Op, its array, and what is shown and sent. */
export const loads = {
  flags: { id: "flags.list", root: "flags", label: "key", value: "key" },
  insights: { id: "insights.list", root: "insights", label: "name", value: "id" },
  scripts: { id: "scripts.list", root: "scripts", label: "name", value: "id" },
  schedules: { id: "script_schedules.list", root: "schedules", label: "name", value: "name" },
};

const limit = {
  name: "limit",
  label: "Limit",
  at: "query.limit",
  type: "number",
  default: 50,
  description: "Max number of results to return",
};
const search = {
  name: "search",
  label: "Search",
  at: "query.q",
  type: "string",
  description: "Only results that contain this text",
};
const appUserId = {
  name: "appUserId",
  label: "App User ID",
  type: "string",
  placeholder: "user_42",
  description: "The user's ID in your app",
};
const userId = {
  name: "userId",
  label: "Ket User ID",
  at: "path.user_id",
  type: "string",
  required: true,
  placeholder: "usr_...",
  description:
    "The ID Ket gives the user, as in the user of a hook. Find it by app user ID with User: Get Many.",
};
const kvKey = {
  name: "key",
  label: "Key",
  at: "path.key",
  type: "string",
  required: true,
  placeholder: "credits",
};
const ttl = {
  name: "ttlMs",
  label: "Expires After (Ms)",
  at: "body.ttl_ms",
  type: "number",
  description: "Delete the entry after this many milliseconds",
};
const idem = {
  name: "idempotencyKey",
  label: "Idempotency Key",
  at: "body.idem",
  type: "string",
  description: "A retry with the same key changes nothing twice",
};
const flagKey = {
  name: "flagKey",
  label: "Flag",
  at: "path.key",
  type: { load: "flags" },
  required: true,
};
const incident = [
  {
    name: "incidentId",
    label: "Incident ID",
    at: "path.id",
    type: "string",
    required: true,
    placeholder: "inc_...",
  },
];
// incidents belong to the organization; both ids make them the project's
const incidentScope = { project_id: "$projectId", env_id: "$envId" };

export const resources = [
  {
    value: "event",
    name: "Event",
    operations: [
      {
        value: "capture",
        name: "Capture",
        action: "Capture an event",
        description: "Store an event of a user",
        id: "events.capture",
        fields: [
          {
            name: "event",
            label: "Event Name",
            at: "body.events[0].event",
            type: "string",
            required: true,
            placeholder: "order_paid",
          },
          { ...appUserId, at: "body.events[0].app_user_id", required: true },
          {
            name: "properties",
            label: "Properties",
            at: "body.events[0].properties",
            type: "json",
            description: "The event's properties as a JSON object",
          },
          {
            name: "set",
            label: "Set User Properties",
            at: "body.events[0].set",
            type: "json",
            description: "User properties to set with the event, as a JSON object",
          },
          {
            name: "timestamp",
            label: "Timestamp",
            at: "body.events[0].ts",
            type: "dateTime",
            description: "When it happened. Default: now.",
          },
          {
            name: "uuid",
            label: "UUID",
            at: "body.events[0].uuid",
            type: "string",
            description: "An event with the same UUID is stored once, so a retry adds nothing",
          },
        ],
      },
      {
        value: "getAll",
        name: "Get Many",
        action: "Get many events",
        description: "List the stored events, newest first",
        id: "events.list",
        root: "events",
        fields: [
          { ...limit, at: "body.limit" },
          {
            name: "event",
            label: "Event Name",
            at: "body.events[0]",
            type: "string",
            description: "Only events with this name",
          },
          {
            ...userId,
            at: "body.user_id",
            required: false,
            description: "Only this user's events",
          },
          {
            name: "since",
            label: "Since",
            at: "body.since",
            type: "dateTime",
            description: "Only events from this time on. Default: the last 30 days.",
          },
        ],
      },
    ],
  },
  {
    value: "user",
    name: "User",
    operations: [
      {
        value: "identify",
        name: "Identify",
        action: "Identify a user",
        description: "Link an anonymous ID to an app user ID and set properties",
        id: "events.capture",
        body: { events: [{ event: "$identify" }] },
        fields: [
          { ...appUserId, at: "body.events[0].app_user_id", required: true },
          {
            name: "anonymousId",
            label: "Anonymous ID",
            at: "body.events[0].anonymous_id",
            type: "string",
            description: "The ID the SDK gave the visitor before sign-in",
          },
          {
            name: "set",
            label: "Set Properties",
            at: "body.events[0].set",
            type: "json",
            description: "User properties to set, as a JSON object",
          },
        ],
      },
      {
        value: "get",
        name: "Get",
        action: "Get a user",
        description: "Read a user with its current properties",
        id: "users.get",
        fields: [userId],
      },
      {
        value: "getAll",
        name: "Get Many",
        action: "Get many users",
        description: "Find users by app user ID, email or name",
        id: "users.list",
        root: "users",
        fields: [
          { ...limit, at: "body.limit" },
          {
            name: "search",
            label: "Search",
            at: "body.search",
            type: "string",
            description: "App user ID, anonymous ID, Ket user ID, email or name",
          },
        ],
      },
      {
        value: "setProperties",
        name: "Set Properties",
        action: "Set properties of a user",
        description: "Set or remove properties of a user",
        id: "users.set_properties",
        fields: [
          { ...appUserId, at: "body.app_user_id", required: true },
          {
            name: "set",
            label: "Set",
            at: "body.set",
            type: "json",
            description: "Properties to set, as a JSON object",
          },
          {
            name: "setOnce",
            label: "Set Once",
            at: "body.set_once",
            type: "json",
            description: "Properties to set only where they have no value yet, as a JSON object",
          },
          {
            name: "unset",
            label: "Remove",
            at: "body.unset",
            type: "json",
            description: "Names of the properties to remove, as a JSON array",
          },
        ],
      },
    ],
  },
  {
    value: "store",
    name: "User Store",
    operations: [
      {
        value: "delete",
        name: "Delete",
        action: "Delete a user store entry",
        description: "Delete an entry of a user",
        id: "users.kv_delete",
        fields: [userId, kvKey],
      },
      {
        value: "get",
        name: "Get",
        action: "Get a user store entry",
        description: "Read an entry of a user; its value is null when it does not exist",
        id: "users.kv_get",
        fields: [userId, kvKey],
      },
      {
        value: "getAll",
        name: "Get Many",
        action: "Get many user store entries",
        description: "List the entries of a user",
        id: "users.kv_list",
        root: "entries",
        fields: [
          userId,
          limit,
          {
            name: "prefix",
            label: "Prefix",
            at: "query.prefix",
            type: "string",
            description: "Only keys that start with this text",
          },
        ],
      },
      {
        value: "increment",
        name: "Increment",
        action: "Increment a user store entry",
        description: "Add to a number; a missing entry counts as 0",
        id: "users.kv_incr",
        fields: [
          userId,
          kvKey,
          {
            name: "by",
            label: "By",
            at: "body.by",
            type: "number",
            required: true,
            default: 1,
            description: "The amount to add; a negative one subtracts",
          },
          idem,
          ttl,
        ],
      },
      {
        value: "set",
        name: "Set",
        action: "Set a user store entry",
        description: "Write an entry of a user",
        id: "users.kv_set",
        fields: [
          userId,
          kvKey,
          {
            name: "value",
            label: "Value",
            at: "body.value",
            type: "json",
            required: true,
            description: 'Any JSON value; text needs quotes, as in "gold"',
          },
          idem,
          ttl,
        ],
      },
    ],
  },
  {
    value: "flag",
    name: "Flag",
    operations: [
      {
        value: "get",
        name: "Get",
        action: "Get a flag",
        description: "Read a flag and its state in the environment",
        id: "flags.get",
        fields: [flagKey],
      },
      {
        value: "getAll",
        name: "Get Many",
        action: "Get many flags",
        description: "List the flags with their state in the environment",
        id: "flags.list",
        root: "flags",
        fields: [limit, search],
      },
      {
        value: "setState",
        name: "Set State",
        action: "Set the state of a flag",
        description: "Turn a flag on or off, or change its rollout",
        id: "flags.set_state",
        fields: [
          flagKey,
          {
            name: "comment",
            label: "Reason",
            at: "body.comment",
            type: "string",
            required: true,
            description: "Why: kept in the flag's history and the audit log",
          },
          {
            name: "enabled",
            label: "Enabled",
            at: "body.enabled",
            type: "boolean",
            default: true,
            description: "Whether the flag's rules apply; off serves the off variant to everyone",
          },
          {
            name: "percent",
            label: "Rollout Percent",
            at: "body.rollout.percent",
            type: "number",
            description: "Share of users the rollout rule serves, 0 to 100",
          },
        ],
      },
    ],
  },
  {
    value: "incident",
    name: "Incident",
    operations: [
      {
        value: "acknowledge",
        name: "Acknowledge",
        action: "Acknowledge an incident",
        description: "Stop the repeat notifications of an open incident",
        id: "alert_incidents.ack",
        body: incidentScope,
        fields: incident,
      },
      {
        value: "getAll",
        name: "Get Many",
        action: "Get many incidents",
        description: "List the incidents of the project and the environment",
        id: "alert_incidents.list",
        root: "incidents",
        query: incidentScope,
        fields: [
          limit,
          {
            name: "state",
            label: "State",
            at: "query.state",
            type: [
              ["firing", "Firing"],
              ["pending", "Pending"],
              ["resolved", "Resolved"],
            ],
            default: "firing",
          },
        ],
      },
      {
        value: "resolve",
        name: "Resolve",
        action: "Resolve an incident",
        description: "Close an open incident by hand",
        id: "alert_incidents.resolve",
        body: incidentScope,
        fields: incident,
      },
    ],
  },
  {
    value: "script",
    name: "Script",
    operations: [
      {
        value: "deploy",
        name: "Deploy",
        action: "Deploy a script",
        description: "Make a version of a script live in the environment",
        id: "scripts.deploy",
        fields: [
          {
            name: "scriptId",
            label: "Script",
            at: "path.script_id",
            type: { load: "scripts" },
            required: true,
          },
          {
            name: "versionId",
            label: "Version ID",
            at: "body.version_id",
            type: "string",
            required: true,
            placeholder: "scv_...",
          },
          {
            name: "track",
            label: "Track",
            at: "body.track",
            type: [
              ["canary", "Canary"],
              ["stable", "Stable"],
            ],
            default: "stable",
          },
          {
            name: "rolloutBp",
            label: "Canary Share (Basis Points)",
            at: "body.rollout_bp",
            type: "number",
            description: "Share of users a canary serves: 1000 is 10%",
          },
          {
            name: "reason",
            label: "Reason",
            at: "body.reason",
            type: "string",
            description: "Why: kept on the deployment and in the audit log",
          },
        ],
      },
      {
        value: "runJob",
        name: "Run Job",
        action: "Run a scheduled job of a script",
        description: "Run a cron job of a deployed script once, now",
        id: "script_schedules.run",
        fields: [
          {
            name: "scriptId",
            label: "Script",
            at: "body.script_id",
            type: { load: "scripts" },
            required: true,
          },
          {
            name: "schedule",
            label: "Schedule",
            at: "body.name",
            type: { load: "schedules" },
            required: true,
          },
        ],
      },
    ],
  },
  {
    value: "insight",
    name: "Insight",
    operations: [
      {
        value: "getAll",
        name: "Get Many",
        action: "Get many insights",
        description: "List the saved insights",
        id: "insights.list",
        root: "insights",
        fields: [limit, search],
      },
      {
        value: "run",
        name: "Run",
        action: "Run an insight",
        description: "Run a saved insight and return its result",
        id: "insights.run",
        fields: [
          {
            name: "insightId",
            label: "Insight",
            at: "path.id",
            type: { load: "insights" },
            required: true,
          },
          {
            name: "params",
            label: "Params",
            at: "body.params",
            type: "json",
            description: "Values of an SQL insight's parameters, as a JSON object",
          },
          {
            name: "refresh",
            label: "Refresh",
            at: "body.refresh",
            type: "boolean",
            default: false,
            description: "Whether to run it again instead of using the cached result",
          },
        ],
      },
    ],
  },
];
