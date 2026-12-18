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
| Owner | mainnet: the founder's wallet, which signs no routine work. Testnet: a server key held by trnch. `Ownable2Step`, renounce disabled | admin functions below |
| Operator | a server key held by trnch, set at deployment, replaced or removed by the owner (`setOperator`) | markets on approved feeds, slots, caps, band, pause (not an owner pause) |
| Anyone | any account or keeper | `createSeries`, `mint`, `recombine`, `settle`, `settleFallback`, `settleNeutral`, `redeem`, `applyFees`, `sweepFees` |
| `TrnchLsp` | the deploying contract | the only minter and burner of its side tokens |

### What the owner can do

- Add markets (symbol, Chainlink proxy, heartbeat, band, caps) and schedule slots in advance.
- Change a market band (series created afterwards only) and its caps: `depositCap` (open collateral of the market) and
  `perAddressCap` (per `msg.sender` and series, 0 = none). Caps only limit `mint`.
- Propose fees and fee recipient: each fee capped at 1 % by a constant, applicable 24 h after the proposal and lapsing
  7 days after that; series created afterwards only. A pending proposal can be revoked.
- Pause `createSeries` and `mint`.
- Cancel a series (corporate action the feed does not adjust, such as a split): one proposal per series, ever. The
  proposal can be revoked only during its first 5 minutes (`CANCEL_REVOKE_WINDOW`). Anyone can execute it from 24 h after the proposal until
  `mintClose` (expiry - 2 h); it cannot lapse by waiting. A cancelled series is settled by anyone through `settle` at
  the TWAP of the hour that starts at the proposal, clamped to the band, with no settlement fee. On 0.5 %
  deviation feeds that hour often holds no new round, so the price can already be on chain when the owner proposes;
  the revoke is open for 5 minutes only, and should be signed together with each proposal. If the window cannot be walked (stale feed, phase change), `settleFallback` settles on the round in force at the
  window end, 72 h after it, if positive. Minting is suspended while a proposal is pending or executed. Every created
  series can be cancelled: a proposal made right after creation leaves at least 1 h of execution window. Holders can
  exit by recombining during the 24 h delay.

### What the operator can do

The operator lets the schedule run without the owner signing routine work. Its actions take effect at once, with no
delay; the owner's brake is `setOperator(address(0))`, then a pause.

- Add a market, only on a feed the owner approved (at deployment or with `setFeedApproved`). A compromised operator
  can still list an approved feed under a misleading symbol; the trnch site lists markets from its own allowlist.
- Schedule slots, each expiring at most `MAX_SCHEDULE_HORIZON` (400 days) ahead, so no far-future slot can block a
  market.
- Change caps and the band of a market (series created afterwards only for the band).
- Pause and resume `createSeries` and `mint`, but never lift or repeat a pause set by the owner (`ownerPaused`). A
  pause, by either role, can make the creation window of a slot lapse: that series is then never created, no funds
  are at stake.
- It cannot touch fees, cancellations, feeds approval, ownership, collateral, created series or settlements.
- It survives an ownership transfer: the new owner rotates it with `setOperator`.

### What neither role can do

- Move collateral: no owner path transfers USDG; fees go only to the fee recipient through `sweepFees`.
- Change a created series (range, fees, feed, times) or a settlement.
- Block `recombine`, `settle`, `settleFallback`, `settleNeutral`, `redeem` or token transfers (the pause covers only
  `createSeries` and `mint`).
- Upgrade the contracts: no proxy, no `delegatecall`, no payable function.

### Defenses

- Deterministic price: the caller passes only the round in force at the window start, any other id reverts, and the
  result does not depend on the caller. One Chainlink phase per window: if the proxy moves to a new phase at or before
  the window end, `settle` and `createSeries` revert and the fallback path applies.
- Gas guard: a feed read that fails because the caller sent too little gas reverts instead of being read as a missing
  round.
- Liveness: `settle` after expiry; `settleFallback` after 72 h, on the last positive round published at or before
  expiry, however old (multi-day closures, phase change); `settleNeutral` at 0.5 / 0.5 after 14 days (dead feed).
- Exits: `recombine` is free and never paused until settlement; a pair is always worth exactly 1 USDG.
- Accounting: inflows measured by balance difference, outflows through `SafeERC20`, `nonReentrant` on every state
  change that moves USDG, payouts floored and fees rounded up, redemption bounded by the collateral of the series.
- Bounds: fee cap 1 %, band 10 % to 90 %, at most 200 rounds per window, per-market and per-address deposit caps (a per-transaction cap was removed: splitting transactions bypasses it). One address can still use several addresses; the caps raise the cost of filling a market, they do not stop it.
- Timing: series creation from start + 30 min to expiry - 27 h, mint until expiry - 2 h, fees applied by the next
  `createSeries` once executable, so the fees of a series do not depend on who creates it.

### Trust assumptions and accepted residual risks

- Chainlink: proxies report honest prices, `updatedAt` is the publication time, each phase starts at round 1. Only
  standard Chainlink proxies are listed as markets (reads of about 10-30 k gas); feeds with non-standard or expensive
  reads are out of scope. A later phase that reuses an earlier aggregator is outside this model.
- Feed resolution: the stock feeds publish on a 0.5 % deviation or after 24 h and nothing in between, so a move smaller
  than one step never reaches the settlement, and an hour can hold a single round or none. The payout error is
  step / (2 x band): `MIN_BAND_BPS` is 10 % so that it stays at or below 2.5 % of a pair. For the same reason the
  cancellation price (the hour that starts at the proposal) is often already on chain when the owner proposes: sign the
  revoke together with each proposal. Open questions to Chainlink before mainnet: how each feed moves through a split or
  a dividend, and whether a round can carry an `updatedAt` earlier than the block that first shows it.
- USDG: centrally issued. A freeze of the contract by the issuer locks every USDG movement until it is lifted; there is
  no rescue path by design.
- Sequencer: no uptime feed on Robinhood Chain; downtime is covered by the 72 h fallback and the 14-day neutral path.
- Calendar: slots are computed off chain (holidays, half days, daylight saving). One slot per expiry date is
  recommended, since side-token symbols derive from the market symbol and the expiry date.
- An expired series that is not settled keeps counting against its market deposit cap until it is settled.
- The settlement result is determined by on-chain data from expiry on, and a cancelled series is settled before expiry:
  any Long / Short pool or hook must stop swaps from `expiry - SETTLE_WINDOW` and whenever a cancellation is pending or
  executed. No such pool or hook exists in this repository yet.
- After a fallback on an old round the payout can differ from the price at the next market open; the contract takes the
  last round published at or before expiry as the price.
- After 72 h the first caller chooses between the TWAP settlement and the fallback price; after 14 days, the neutral
  path. `settleNeutral` does not check that `settle` or `settleFallback` would have worked: any caller can force 0.5 /
  0.5 on a series nobody settled in 14 days. Keepers must settle within 14 days (the paths are open from expiry and
  expiry + 72 h).
- `perAddressCap` counts `msg.sender`. A future zap or router that mints for users is one `msg.sender` and shares one
  cap; it will need explicit handling (its own cap logic or an allowlist) before it is supported. Up to a few micro-USDG of rounding dust can remain in a series.

### Invariants tested

Stateful fuzzing (`test/TrnchLspInvariant.t.sol`) with random mints, recombines, redemptions, prices, overlapping
Chainlink phases, time jumps, settlements by several callers and hints, fallbacks, neutral settlements, cancellations,
fee proposals and sweeps:

- USDG held >= collateral of all series + accrued fees.
- Before settlement, Long supply == Short supply == collateral; after, what remains to pay fits in the collateral and
  `longPayout` matches `payoutAt(settlePrice)`.
- No actor withdraws more USDG than it deposited.
- No mint after `mintClose` or while a cancellation is pending; no cancellation before 24 h after its proposal or
  after `mintClose`; no second cancellation proposal for a series.
- Settlement independent of the caller; a round of another phase never settles at a different price.
- The zero round never settles a series; fees are applied only within their window and stay <= 1 %.

Unit and fuzz tests: `test/TrnchLsp.t.sol`. Edge cases (overlapping phases, nested proxies, gas limits, windows, caps,
fees): `test/TrnchLspEdgeCases.t.sol`.

### Audits

- Internal reviews, multi-pass: two independent passes following the Pashov Audit Group x-ray method and one pass
  following the z0r0z method. Status: no open issue. Residual risks are listed above as trust
  assumptions.
- 2026-12-13, after five days of continuous testnet runs (526 runs since 2026-12-08, 2,433 transactions, none failed):
  two new independent passes (x-ray and z0r0z methods) on the code with `redeemFor` and `redeemForMany`. No Critical,
  High or Medium issue. Fixed: the owner could revoke a cancel proposal until the last second of the price hour it
  settles at; revoke is now limited to the first 5 minutes (`CANCEL_REVOKE_WINDOW`). Accepted and operational: a keeper
  settles every series and executes every cancel proposal within the hour (otherwise, after 72 h, the first caller can
  choose between `settle` and `settleFallback`); `depositCap` is a launch limiter shared by every address; a keeper
  simulates a `redeemForMany` batch before sending it. Regression and fuzz tests: `test/review/`.
- 2026-12-14, external review by HEY Research Lab at commit 78317e9, including a fork run against the three live
  Chainlink proxies and the live USDG: no Critical, High or Medium issue, two Lows and ten notes. Fixed: `MIN_BAND_BPS`
  raised from 1 % to 10 % (feed step, see trust assumptions); `proposeCancel` requires an execution window of at least
  one hour (a proposal exactly 24 h before `mintClose` was executable for one second only); README revoke window;
  `evm_version` pinned; the deployment tests are run with `-j 1`.
- Rollout: testnet first, monitored continuously for several days, then
  a new review before a mainnet beta.
