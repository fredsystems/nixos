// Subagent provider affinity.
//
// A subagent definition names a model as `provider/model`, so an agent file
// written as `model: opencode/claude-sonnet-5-5` always runs on the OpenCode
// provider -- even when the session that launches it is running the same model
// family through Claude Agent (a Claude subscription) or GitHub Copilot. That
// silently moves work, and billing, to a different provider.
//
// This plugin keeps the *model* an agent asks for but takes the *provider* from
// the session that launches it. When the `subagent` tool is about to start an
// agent whose configured model lives on another provider, it looks for the same
// model on the parent session's provider and passes it as the tool's `model`
// override. Matching is by normalised ID, API model ID or display name, so
// `opencode/claude-sonnet-5-5`, `github-copilot/claude-sonnet-5.5` and
// `claude-agent/sonnet` ("Claude Sonnet 5.5") are all the same model.
//
// It never acts when:
//   - the caller passed an explicit `model` (an explicit request wins),
//   - the agent has no configured model (it already inherits the parent's),
//   - the agent's model is already on the parent's provider,
//   - the parent's provider has no equivalent model (the agent's own model is
//     used, exactly as without this plugin).
//
// Nested launches work the same way: a task-lead started on Claude Agent runs on
// Claude Agent, so the implementers it starts follow it there.

type ModelRef = { providerID: string; id: string; variant?: string };

type ModelInfo = {
  id: string;
  modelID: string;
  providerID: string;
  name: string;
  enabled: boolean;
  variants: ReadonlyArray<{ id: string } | string>;
};

// "Claude Sonnet 5.5", "claude-sonnet-5.5" and "claude-sonnet-5-5" all
// normalise to "claude-sonnet-5-5".
const normalise = (value: string): string =>
  value
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");

const keysOf = (model: {
  id: string;
  modelID?: string;
  name?: string;
}): Set<string> => {
  const keys = new Set<string>([normalise(model.id)]);
  if (model.modelID) keys.add(normalise(model.modelID));
  if (model.name) keys.add(normalise(model.name));
  return keys;
};

const variantIDs = (model: ModelInfo): string[] =>
  model.variants.map((variant) =>
    typeof variant === "string" ? variant : variant.id,
  );

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

const parseRef = (value: string): ModelRef | undefined => {
  const slash = value.indexOf("/");
  if (slash <= 0) return undefined;
  const [id, variant] = value.slice(slash + 1).split("#", 2);
  if (!id) return undefined;
  return {
    providerID: value.slice(0, slash),
    id,
    ...(variant ? { variant } : {}),
  };
};

// The client returns a bare session today; accept the `{ data }` envelope the
// HTTP API uses too, so a client change cannot silently disable the plugin.
const unwrap = (value: any): any =>
  isRecord(value) && isRecord(value.data) && !("id" in value)
    ? value.data
    : value;

export default {
  id: "fredsystems.subagent-provider-affinity",
  async setup(ctx: any) {
    const getSession = async (sessionID: string): Promise<any> =>
      unwrap(await ctx.session.get({ sessionID }));

    // Resolves the model reference a new subagent should use, or undefined to
    // leave the tool call untouched.
    const remap = async (
      sessionID: string,
      agentID: string,
    ): Promise<string | undefined> => {
      const parent = await getSession(sessionID);
      const parentProvider: string | undefined = parent?.model?.providerID;
      if (!parentProvider) return undefined;

      const location = parent?.location?.directory
        ? { directory: parent.location.directory }
        : undefined;
      const agent = (await ctx.agent.get({ agentID, location }))?.data;
      const configured: ModelRef | undefined = agent?.model;
      if (!configured || configured.providerID === parentProvider)
        return undefined;

      const models: ModelInfo[] = [
        ...((await ctx.model.list({ location }))?.data ?? []),
      ];

      // The configured model's own entry, when its provider is available here,
      // contributes its display name as another key to match on.
      const source = models.find(
        (m) => m.providerID === configured.providerID && m.id === configured.id,
      );
      const wanted = keysOf(source ?? { id: configured.id });

      const candidates = models.filter(
        (m) => m.providerID === parentProvider && m.enabled,
      );
      const match = candidates.find((m) =>
        [...keysOf(m)].some((key) => wanted.has(key)),
      );
      if (!match) return undefined;

      const variant =
        configured.variant && variantIDs(match).includes(configured.variant)
          ? `#${configured.variant}`
          : "";
      return `${match.providerID}/${match.id}${variant}`;
    };

    await ctx.tool.hook("execute.before", async (event: any) => {
      if (event.tool !== "subagent" || !isRecord(event.input)) return;
      const input = event.input;
      if (typeof input.model === "string" && input.model !== "") return;
      if (typeof input.agent !== "string" || input.agent === "") return;

      try {
        // A follow-up to an existing child keeps that child's model unless the
        // call switches it to a different agent.
        if (typeof input.sessionID === "string" && input.sessionID !== "") {
          const child = await getSession(input.sessionID);
          if (child?.agent === input.agent) return;
        }

        const model = await remap(event.sessionID, input.agent);
        if (model && parseRef(model)) event.input = { ...input, model };
      } catch (error) {
        // Never block a subagent launch: on any failure the agent's own model
        // is used, exactly as without this plugin.
        console.warn(
          "[subagent-provider-affinity] leaving subagent model unchanged:",
          error,
        );
      }
    });
  },
};
