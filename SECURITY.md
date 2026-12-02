# Security

Report a vulnerability: see [trnch.fun/security](https://trnch.fun/security).

## TrnchLsp

`TrnchLsp` is a Long Short Pair on stock prices, collateralised in USDG, on Robinhood Chain. For each scheduled slot of
a market, 1 USDG mints 1 Long + 1 Short; at expiry the pair shares exactly 1 USDG according to the Chainlink TWAP of the
last hour against a band around the TWAP of the first 30 minutes. `TrnchLspToken` is the ERC-20 of each side, minted and
burned only by `TrnchLsp`. Status: not deployed.

### Roles

| Role | Who | Powers |
|------|-----|--------|
| Owner | a Safe multisig, `Ownable2Step`, renounce disabled | admin functions below |
| Anyone | any account or keeper | `createSeries`, `mint`, `recombine`, `settle`, `settleFallback`, `settleNeutral`, `redeem`, `applyFees`, `sweepFees` |
| `TrnchLsp` | the deploying contract | the only minter and burner of its side tokens |

### What the Safe can do

- Add markets (symbol, Chainlink proxy, heartbeat, band, caps) and schedule slots in advance.
- Change a market band (series created afterwards only) and its deposit caps (caps only limit `mint`).
- Propose fees and fee recipient: each fee capped at 1 % by a constant, applicable 24 h after the proposal and lapsing
  7 days after that; series created afterwards only. A pending proposal can be revoked.
- Pause `createSeries` and `mint`.
- Cancel a series (corporate action the feed does not adjust, such as a split): proposal, then execution between 24 h
  and 72 h later and never after `mintClose` (expiry - 2 h). A cancelled series settles at 0.5 / 0.5 without
  settlement fee. Minting of the series is suspended while a proposal is pending. Every created series can be
  cancelled: a proposal made right after creation leaves at least 1 h of execution window.

### What the Safe cannot do

- Move collateral: no owner path transfers USDG; fees go only to the fee recipient through `sweepFees`.
- Change a created series (range, fees, feed, times) or a settlement.
- Block `recombine`, `settle`, `settleFallback`, `settleNeutral`, `redeem` or token transfers (the pause covers only
  `createSeries` and `mint`).
- Upgrade the contracts: no proxy, no `delegatecall`, no payable function.

### Defenses

- Deterministic price: the settlement and P0 TWAPs follow one canonical rule across Chainlink phases; the caller passes
  only the round in force at the window start, any other id reverts, and the result does not depend on the caller.
- Gas guard: a feed read that fails because the caller sent too little gas reverts instead of being read as a missing
  round.
- Liveness: `settle` after expiry; `settleFallback` after 72 h (round in force at expiry, or 0.5 / 0.5 only when no
  valid round exists or the proxy no longer answers); `settleNeutral` at 0.5 / 0.5 after 14 days.
- Exits: `recombine` is free and never paused until settlement; a pair is always worth exactly 1 USDG.
- Accounting: inflows measured by balance difference, outflows through `SafeERC20`, `nonReentrant` on every state
  change that moves USDG, payouts floored and fees rounded up, redemption bounded by the collateral of the series.
- Bounds: fee cap 1 %, band 1 % to 90 %, at most 200 rounds per window, per-transaction and per-market deposit caps.
- Timing: series creation from start + 30 min to expiry - 27 h, mint until expiry - 2 h, fees applied by the next
  `createSeries` once executable, so the fees of a series do not depend on who creates it.

### Trust assumptions and accepted residual risks

- Chainlink: proxies report honest prices, `updatedAt` is the publication time, each phase starts at round 1. Only
  standard Chainlink proxies are listed as markets (reads of about 10-30 k gas); feeds with non-standard or expensive
  reads are out of scope. A later phase that reuses an earlier aggregator is outside this model.
- USDG: centrally issued. A freeze of the contract by the issuer locks every USDG movement until it is lifted; there is
  no rescue path by design.
- Sequencer: no uptime feed on Robinhood Chain; downtime is covered by the 72 h fallback and the 14-day neutral path.
- Calendar: slots are computed off chain (holidays, half days, daylight saving). One slot per expiry date is
  recommended, since side-token symbols derive from the market symbol and the expiry date.
- An expired series that is not settled keeps counting against its market deposit cap until it is settled.
- The settlement result is determined by on-chain data from expiry on, and a cancelled series is settled before expiry:
  any pool or hook trading side tokens must stop trading before the settlement window.
- After 72 h the first caller chooses between the TWAP settlement and the fallback price; after 14 days, the neutral
  path. Up to a few micro-USDG of rounding dust can remain in a series.

### Invariants tested

Stateful fuzzing (`test/TrnchLspInvariant.t.sol`) with random mints, recombines, redemptions, prices, overlapping
Chainlink phases, time jumps, settlements by several callers and hints, fallbacks, neutral settlements, cancellations,
fee proposals and sweeps:

- USDG held >= collateral of all series + accrued fees.
- Before settlement, Long supply == Short supply == collateral; after, what remains to pay fits in the collateral and
  `longPayout` matches `payoutAt(settlePrice)`.
- No actor withdraws more USDG than it deposited.
- No mint after `mintClose` or while a cancellation is pending; no cancellation outside its window.
- Settlement independent of the caller; a round of another phase never settles at a different price.
- The zero-round fallback is refused while the feed answers; fees are applied only within their window and stay <= 1 %.

Unit and fuzz tests: `test/TrnchLsp.t.sol`. Edge cases (overlapping phases, nested proxies, gas limits, windows, caps,
fees): `test/TrnchLspEdgeCases.t.sol`.

### Audits

- Internal reviews, multi-pass: two independent passes following the Pashov Audit Group x-ray method and one pass
  following the z0r0z method. Status: no open issue. Residual risks are listed above as trust
  assumptions.
- Rollout: testnet first, monitored continuously for several days, then
  a new review before a mainnet beta.
