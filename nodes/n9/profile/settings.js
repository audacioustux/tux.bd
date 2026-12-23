// Only copy preferences. In particular, never inherit the laptop's browser or credentials.
const [source, dest] = Bun.argv.slice(2);
const load = async name => Bun.YAML.parse(await Bun.file(`${source}/${name}.yml`).text());
const settings = await load("config");
const { baseUrl, api, compat, models } = (await load("models")).providers.omniroute;
if (baseUrl !== "https://omni.tux.bd/v1") throw Error("Review the OmniRoute endpoint");
const allowed = (role, selector) => role === "web"
  ? ["web/parallel", "web/exa", "web/duckduckgo"].includes(selector)
  : /^omniroute\/[^,\s]+$/.test(selector);
if (!settings.modelRoles?.default || !Object.entries(settings.modelRoles).every(([role, model]) => allowed(role, model))) {
  throw Error("Expected OmniRoute models and approved search engines");
}

const omniroute = {
  baseUrl, api, compat, models,
  apiKey: '!cat "$HOME/.omp/agent/omni.tux.bd.key"',
};
const { modelRoles, retry, advisor, task, lsp, theme, composer, statusLine, symbolPreset, tui, setupVersion } = settings;
// The laptop's emergency direct route has no credentials on n9.
const fallbackChains = Object.fromEntries(
  Object.entries(retry?.fallbackChains ?? {}).map(([role, chain]) => [role, chain.filter(model => allowed(role, model))]),
);
const profile = {
  modelRoles, retry: { ...retry, fallbackChains }, advisor,
  task: { ...task, maxConcurrency: 40 }, lsp, theme, composer, statusLine, symbolPreset, tui, setupVersion,
  terminal: { showImages: settings.terminal?.showImages },
  browser: { relay: false, relayUrl: "http://127.0.0.1:19222", headless: true },
  update: { auto: false },
  dev: { autoqaConsent: "denied" },
  session: { maxCost: 0.25 },
};
await Bun.write(`${dest}/config.yml`, JSON.stringify(profile, null, 2));
await Bun.write(`${dest}/models.yml`, JSON.stringify({ providers: { omniroute } }, null, 2));
