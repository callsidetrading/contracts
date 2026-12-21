/** Extracts creation bytecode from Safe's published packages, for tests and local deployments. */
const root = `${import.meta.dir}/../node_modules/@safe-global`;
const sources = {
  SafeL2: 'safe-contracts/build/artifacts/contracts/SafeL2.sol/SafeL2.json',
  SafeProxyFactory: 'safe-contracts/build/artifacts/contracts/proxies/SafeProxyFactory.sol/SafeProxyFactory.json',
  CompatibilityFallbackHandler:
    'safe-contracts/build/artifacts/contracts/handler/CompatibilityFallbackHandler.sol/CompatibilityFallbackHandler.json',
  MultiSendCallOnly: 'safe-contracts/build/artifacts/contracts/libraries/MultiSendCallOnly.sol/MultiSendCallOnly.json',
  SafeWebAuthnSignerFactory:
    'safe-passkey/build/artifacts/contracts/SafeWebAuthnSignerFactory.sol/SafeWebAuthnSignerFactory.json',
};
const out: Record<string, string> = {};
for (const [name, path] of Object.entries(sources)) out[name] = (await Bun.file(`${root}/${path}`).json()).bytecode;
await Bun.write(`${import.meta.dir}/../test/vectors/safe.json`, JSON.stringify(out));
