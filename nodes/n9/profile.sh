#!/usr/bin/env bash
# Send only the operator's OMP preferences, managed skills and a dedicated gateway key.
set -euo pipefail
umask 077
[[ ! -t 1 ]] || { echo 'Run task n9:profile, not this script directly.' >&2; exit 2; }
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/agent"
# Parse YAML, not the credential store. A laptop update must not turn on the personal browser.
# shellcheck disable=SC2016 # JavaScript templates and a literal $HOME for the remote host.
bun -e '
  const [src, dest] = process.argv.slice(1);
  const load = async name => Bun.YAML.parse(await Bun.file(`${src}/${name}.yml`).text());
  const settings = await load("config");
  const { baseUrl, api, compat, models } = (await load("models")).providers.omniroute;
  if (baseUrl !== "https://omni.tux.bd/v1") throw Error("Review the OmniRoute endpoint");
  const omniroute = {baseUrl, api, compat, models, apiKey: `!cat "$HOME/.omp/agent/omni.tux.bd.key"`};
  const {modelRoles, retry, task, lsp, theme, composer, statusLine, symbolPreset, tui, setupVersion} = settings;
  if (!modelRoles?.default?.startsWith("omniroute/")) throw Error("Expected an OmniRoute default");
  const profile = {modelRoles, retry, task, lsp, theme, composer, statusLine, symbolPreset, tui, setupVersion,
    browser: {relay:false, relayUrl:"http://127.0.0.1:19222", headless:true},
    update: {auto:false}, dev: {autoqaConsent:"denied"}, session: {maxCost:0.25}};
  await Bun.write(`${dest}/config.yml`, JSON.stringify(profile, null, 2));
  await Bun.write(`${dest}/models.yml`, JSON.stringify({providers:{omniroute}}, null, 2));
' "$HOME/.omp/agent" "$stage/agent"
cp -R "$HOME/.agents/skills" "$stage/skills"
if [[ -d $HOME/.omp/agent/skills/orchestrating-parallel-delivery ]]; then
  cp -RL "$HOME/.omp/agent/skills/orchestrating-parallel-delivery" "$stage/skills/"
fi
[[ -s $1/omni.tux.bd.key ]] || { echo "Missing $1/omni.tux.bd.key" >&2; exit 1; }
install -m0600 "$1/omni.tux.bd.key" "$stage/agent/"
tar -C "$stage" -cf - skills agent
