// Only copy preferences. In particular, never inherit the laptop's browser or credentials.
const [source, dest] = Bun.argv.slice(2);
const load = async name => Bun.YAML.parse(await Bun.file(`${source}/${name}.yml`).text());
const settings = await load("config");
const { baseUrl, api, compat, models } = (await load("models")).providers.omniroute;
if (baseUrl !== "https://omni.tux.bd/v1") throw Error("Review the OmniRoute endpoint");
if (!settings.modelRoles?.default?.startsWith("omniroute/")) throw Error("Expected an OmniRoute default");

const omniroute = {
  baseUrl, api, compat, models,
  apiKey: '!cat "$HOME/.omp/agent/omni.tux.bd.key"',
};
const { modelRoles, retry, task, lsp, theme, composer, statusLine, symbolPreset, tui, setupVersion } = settings;
const profile = {
  modelRoles, retry, task, lsp, theme, composer, statusLine, symbolPreset, tui, setupVersion,
  browser: { relay: false, relayUrl: "http://127.0.0.1:19222", headless: true },
  update: { auto: false },
  dev: { autoqaConsent: "denied" },
  session: { maxCost: 0.25 },
};
await Bun.write(`${dest}/config.yml`, JSON.stringify(profile, null, 2));
await Bun.write(`${dest}/models.yml`, JSON.stringify({ providers: { omniroute } }, null, 2));
