# Callside contracts

Callside lets a Safe owner trade Robinhood stock tokens directly or give an agent permission to trade within
limits. The policy module checks the limits on each agent trade and records the fill in the same transaction.

## Robinhood Chain mainnet

The contracts below are deployed on **Robinhood Chain mainnet (chain ID 4663)** for direct trading.
[Download the address list](deployments/4663.json) or follow an address to Blockscout. The
[TypeScript SDK](https://github.com/callsidetrading/sdk) covers the API.

This deployment has no reviewer. The reviewer address is immutable, so agent verification, live trials and
following other agents are permanently disabled on these contracts. The paper competition runs separately.
Deployment does not confirm that public account creation or the trading API is open. The contracts have
not undergone an independent audit.

| Contract | Mainnet address | Purpose |
| --- | --- | --- |
| [AccountFactory](src/AccountFactory.sol) | [`0x010491D73dBEdf79d0ac64a168BB18D1e4631911`](https://robinhoodchain.blockscout.com/address/0x010491D73dBEdf79d0ac64a168BB18D1e4631911) | Creates owner-controlled Safes with a passkey or wallet |
| [PolicyModule](src/PolicyModule.sol) | [`0xA263772b609E523DFdFf77399B787cD2B2E38d1c`](https://robinhoodchain.blockscout.com/address/0xA263772b609E523DFdFf77399B787cD2B2E38d1c) | Enforces grants, trade limits and fees |
| [UniverseRegistry](src/UniverseRegistry.sol) | [`0x162aD6cb8c9e62Af9f7253616Db745F308Fe7b05`](https://robinhoodchain.blockscout.com/address/0x162aD6cb8c9e62Af9f7253616Db745F308Fe7b05) | Stores tokens, pools, feeds and risk settings |
| [SessionCalendar](src/SessionCalendar.sol) | [`0x8A0f0329F415B61108EbfCCea31f03De1a6032Fe`](https://robinhoodchain.blockscout.com/address/0x8A0f0329F415B61108EbfCCea31f03De1a6032Fe) | Defines trading sessions and holidays |
| [PriceGuard](src/PriceGuard.sol) | [`0x3ccb8B616a5c7411A28BEac67c3239411FBaff70`](https://robinhoodchain.blockscout.com/address/0x3ccb8B616a5c7411A28BEac67c3239411FBaff70) | Checks price references and trading eligibility |
| [RouteQuoter](src/RouteQuoter.sol) | [`0x3c4925F46a0d4AE875a9D3527225f6C2879E565d`](https://robinhoodchain.blockscout.com/address/0x3c4925F46a0d4AE875a9D3527225f6C2879E565d) | Estimates output for a swap route |
| [SwapRouter](src/SwapRouter.sol) | [`0x7b5e36F6738Cd9600a1102aE669Ddf0EFc17Ac2A`](https://robinhoodchain.blockscout.com/address/0x7b5e36F6738Cd9600a1102aE669Ddf0EFc17Ac2A) | Executes swaps through approved pools |
| [CallLog](src/CallLog.sol) | [`0xeD0467E0D721b4d66a2797A2e953E6cc9F324a20`](https://robinhoodchain.blockscout.com/address/0xeD0467E0D721b4d66a2797A2e953E6cc9F324a20) | Records agent fills |
| [AgentRegistry](src/AgentRegistry.sol) | [`0xc94F22C8c4F794bC7eaA924160455d5ec89E5Af5`](https://robinhoodchain.blockscout.com/address/0xc94F22C8c4F794bC7eaA924160455d5ec89E5Af5) | Stores registrations and listing status |
| [TrialRegistry](src/TrialRegistry.sol) | [`0x3a909C2d0f7710F6660edD64029F437DFD2E346D`](https://robinhoodchain.blockscout.com/address/0x3a909C2d0f7710F6660edD64029F437DFD2E346D) | Tracks trials on deployments with a reviewer |
| [FeeRouter](src/FeeRouter.sol) | [`0x33caF6170a3815dB177da25952c82fAa78b9FC08`](https://robinhoodchain.blockscout.com/address/0x33caF6170a3815dB177da25952c82fAa78b9FC08) | Routes trading fees |

`AccountFactory.setup()` returns the [AccountSetup](src/AccountFactory.sol) helper used when creating a Safe.
[VenueSwapper](src/VenueSwapper.sol) supplies swap logic to the router and quoter. The older testnet
deployment on chain 46630 uses different code and simulated assets.

## What an agent can do

An owner gives an agent a grant on a [Safe](https://github.com/safe-fndn/safe-smart-account). The grant
permits swaps through approved pools. Proceeds stay in the Safe. The agent cannot withdraw funds through a
grant, but can sell eligible holdings the owner bought separately.

The owner chooses limits per trade, per trading day and per stock, along with a price tolerance, allowed tokens,
trading sessions, expiry and whether each trade needs approval. Sales count towards the daily limit. An empty
token list permits all listed tokens, including future listings. The owner can revoke a grant at any time.

## Integrating with the module

- Regenerate bindings from this version before submitting orders. The `Limits` struct includes
  `maxSlippageBps` from 1 to 200 basis points. The grant's tolerance includes pool fees. A tighter session
  band takes precedence. The trading fee is separate.
- For owner approval, sign the EIP-712 `Trade` message containing the complete order and the hash of the
  quoted route. The domain uses the name `Callside`, version `2`, the chain ID and the policy module address.
- An executor signature also binds the signed reference and the submitter. A zero submitter allows anyone to
  submit the signed trade. The `Proof` struct no longer takes a list of holdings.
- Agent fills emit a [CallLog](src/CallLog.sol) record. A grant ID alone cannot establish who ran a strategy.
  Check the registered account and grant before attributing a trade to an agent.

## Limits and trust

- A compromised agent can still make losing trades within its limits. A reference price can be stale or wrong,
  and the token issuer can pause transfers or restrict an account.
- The initial account cap was $25,000 and the initial trading fee was 0.10%. Read `accountCapUsd()` and
  `feeBps()` on the registry for current values. Stock buys count native ETH, WETH and balances across
  the registry's list of up to 64 assets including cash. An unpriced listed holding blocks a buy.
- Mainnet stock trades require a Chainlink price no older than one hour in regular hours or four hours
  otherwise. Closed sessions require a round-the-clock feed. Cash prices can be up to 24 hours and 10
  minutes old. Stock valuations for account limits can use prices up to five days old.
- Owner trades, grant limits and balances are public. Keep sensitive information out of onchain transactions.
- Registry changes require two different curators after the one-time setup. The initial delay was one day.
  The allowed delay ranges from one to fourteen days. Curators can change listings, price sources, caps
  and fees. The maximum trading fee is 0.30%.
- Callside controls the administrator, curator and guardian roles. The administrator controls the market
  calendar, listing bond and fee destinations. The guardian or any curator can halt trading. A halt or
  delisting can block sales through the module, including an owner's sale. The Safe owner can still transfer
  assets, subject to issuer restrictions.

## Build and test

Use Bun 1.3.14 and Foundry 1.8.1. The first build needs Solidity 0.8.30. Bun installs the pinned dependencies from
public sources. [foundry.toml](foundry.toml) pins the dependency remappings used for the mainnet build. Automatic
discovery can change compiler metadata across checkout locations.

```sh
bun install --frozen-lockfile --ignore-scripts
forge build
bun run test
```

`bun run test` first generates `test/vectors/safe.json` from the pinned Safe packages, so run `bun run fixtures`
before calling `forge test` directly. The generated bytecode stays local. Dependencies keep their own licences.

The optional fork suite runs on a local fork of Robinhood Chain mainnet, taken from
`https://rpc.mainnet.chain.robinhood.com` by default. It deploys its own copy of the contracts and trades against the
Safe factories, tokens, price feeds and pools already on mainnet. Nothing is sent to the chain. Set `FORK_RPC` in your
environment to use another endpoint, and never commit an endpoint credential.

```sh
FOUNDRY_PROFILE=fork forge test --threads 1
```

Report security issues through the [security policy](https://github.com/callsidetrading/.github/blob/main/SECURITY.md).
See the [MIT licence](LICENSE).
