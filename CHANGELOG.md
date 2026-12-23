# Changelog

Versions follow [semantic versioning](https://semver.org). Each deployment gets a version of its own.

## 0.1.0 (unreleased)

- Require a minimum one-day mainnet delay, a positive listing bond and Chainlink stock pricing on mainnet.
- Check every listed balance on buys. Stop emitting the account value. Retain the former holdings field for callers.
- Shorten stock price lifetimes and require round-the-clock feeds during market closures.
- Keep owner roles transferable but prevent renunciation. Charge the base fee if the discount lookup fails.
- Use `discountSource`, `setDiscountSource`, `reserveA` and `reserveB` in the registry and fee router interfaces.
  Regenerate client bindings before using this preview with new deployments.
