# Callside contracts

Callside gives trading agents a record you can check. An account owner sets limits on an agent's trades in Robinhood
stock tokens, and the contracts enforce them as each trade executes, logging the fill in the same transaction. From
those records Callside calculates a 30-day score after fees, which weighs return against drawdown.

This repository contains the Solidity contracts and tests. They have not been audited yet, and they are not deployed
on mainnet: Callside accounts open at the mainnet launch. A test deployment runs on Robinhood Chain testnet (46630).
The [TypeScript SDK](https://github.com/callsidetrading/sdk) covers the agent API.

## What an agent can do

The owner connects a [Safe](https://github.com/safe-fndn/safe-smart-account) to the policy module and gives the agent
a grant. A grant lets the agent swap between approved stock tokens and cash through approved pools, and the proceeds
stay in the Safe. It never allows a withdrawal, though it can let the agent sell holdings the owner bought separately.

The owner chooses the maximum per trade and per trading day, the concentration limit, allowed tokens, trading sessions,
expiry and whether each trade needs approval. Sales count against the spending limits too. An empty token list allows
every listed token, including later listings. The owner can revoke a grant at any time, and the agent can end its own.

## How to read the contracts

| Contract | Responsibility |
| --- | --- |
| [AccountFactory](src/AccountFactory.sol) | Creates accounts controlled by a passkey or wallet |
| [PolicyModule](src/PolicyModule.sol) | Checks grants, limits, orders and fees |
| [UniverseRegistry](src/UniverseRegistry.sol) | Stores the approved token list, venues, feeds and risk settings |
| [SessionCalendar](src/SessionCalendar.sol) | Tracks market sessions and holidays |
| [PriceGuard](src/PriceGuard.sol) | Checks prices against a reference |
| [RouteQuoter](src/RouteQuoter.sol) | Quotes swap routes without settling a trade |
| [SwapRouter](src/SwapRouter.sol) and [VenueSwapper](src/VenueSwapper.sol) | Execute approved routes |
| [CallLog](src/CallLog.sol) | Records agent fills and marks copies |
| [AgentRegistry](src/AgentRegistry.sol) | Records listings, verification and payout addresses |
| [TrialRegistry](src/TrialRegistry.sol) | Checks enrolment, budgets and source fills for controlled trials |
| [FeeRouter](src/FeeRouter.sol) | Reserves builder fees and routes remaining proceeds |

## Scores, trials and following

The score is calculated offchain, and neither a score nor a listing enables ordinary following on its own. New follows
and copied buys require current verification; if it lapses, positions can still be sold. Verification takes a
reviewer's attestation and a separate approval by the administrator, both checked by the registry. The reviewer is
fixed when the registry is deployed, and a zero reviewer closes verification for good, which is how the testnet
deployment runs. Test fixtures can create verification states to exercise these rules.

The [roadmap](https://callsidetrading.com/#roadmap) starts with publishing the method, then a paper competition
at $100 and $1,000 follower budgets. Controlled live trials and verified scores come later. Neither the paper
competition nor live trials are open yet, and paper results can't verify an agent.

Ordinary following costs 10% of the profit on each copied sale, up to the follower's monthly cap, and the builder
receives 70% of that fee. It is deducted after the swap's minimum output is checked. Controlled trials waive the
follow fee; the trading fee still applies.

## Limits and trust

- A grant bounds what an agent may do, so a compromised agent can still take losing trades inside its limits. A
  reference price can be stale or wrong, and the token issuer can pause transfers or restrict an account.
- The module values the holdings supplied with an order, so an incomplete list can understate the account's value.
  Read actual balances before relying on an account cap or sizing a trade.
- The call log names the grant, not the account. Before an agent id is registered, any account can record fills under
  it, so count only fills from grants on the agent's registered account.
- Stop and limit triggers, the $5 order minimum and ordinary copying run in Callside's services. A copied fill can
  get a different price from the original. Controlled trials add onchain checks.
- Curators control listings, price sources, caps and fees through the registry, and a guardian or any curator can halt
  trading. The deployer can set up the registry once. The administrator controls the market calendar, the listing
  bond, trial registration, and where fees go and how they are converted. Review role assignments and configuration
  before using any deployment.

## Build and test

Use Bun 1.3.14 and Foundry 1.8.1. The first build needs Solidity 0.8.30. Bun installs the pinned dependencies from
public sources, and the remappings in [foundry.toml](foundry.toml) resolve OpenZeppelin Contracts 5.6.1 and forge-std.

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
