# Changelog

## Robinhood Chain mainnet · 2026-12-23

- Record the [11 application addresses](deployments/4663.json) for the direct trading deployment on chain 4663.
  A zero reviewer disables verification, following and live trials.
- Add a grant price tolerance of 1–200 basis points including pool fees. Reject fills outside the tighter of
  that tolerance and the applicable market band.
- Bind owner approvals to the order and quoted route. Bind executor signatures to the reference and submitter
  as well. Regenerate bindings for the updated `Limits` and `Proof` structs.
- Require the account factory to return the predicted Safe. Allow anyone to sweep stray router balances to
  the fee router. Limit fee conversion losses to 0.5% against the reference.
- Value holdings using the remaining feed if the other feed reverts. An unpriced listed balance blocks buys.
- Pin Solidity dependency remappings for reproducible compiler metadata.

## Earlier preview

- Require a minimum one-day mainnet delay, a positive listing bond and Chainlink stock pricing on mainnet.
- Check every listed balance on buys and stop emitting the account value.
- Shorten stock price lifetimes and require round-the-clock feeds during market closures.
- Keep owner roles transferable but prevent renunciation. Charge the base fee if the discount lookup fails.
- Use `discountSource`, `setDiscountSource`, `reserveA` and `reserveB` in the registry and fee router interfaces.
