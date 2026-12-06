# trnch-lsp

Long Short Pair on stock prices for Robinhood Chain, by trnch.

1 USDG mints 1 Long + 1 Short token for a weekly series. At expiry the pair shares exactly 1 USDG according to the
Chainlink price of the stock against a band set at the start of the series. Fully collateralised: no liquidation, no
funding, the maximum loss of a position is its cost. A Long + Short pair can be recombined into 1 USDG at any time
before settlement.

| Contract | Role | Address |
|----------|------|---------|
| `TrnchLsp` | Markets, series, mint, recombine, settlement, redemption | mainnet: not deployed |
| `TrnchLspToken` | ERC-20 of each side of a series (6 decimals) | created per series |

### Robinhood Chain testnet (46630), internal testing

| Contract | Address |
|----------|---------|
| `TrnchLsp` | [`0x8c8d141620D011B1a11203186e92F256b4Ee9971`](https://explorer.testnet.chain.robinhood.com/address/0x8c8d141620D011B1a11203186e92F256b4Ee9971) |
| `MockUSDG` (free mint, 6 decimals) | [`0xc0980Ec382516C06956d174DCbE3aA45fD2B15F9`](https://explorer.testnet.chain.robinhood.com/address/0xc0980Ec382516C06956d174DCbE3aA45fD2B15F9) |
| `MockFeed` TSLA (market 1) | [`0x9355657721bf54385d22Ce3f64F287045f6b859A`](https://explorer.testnet.chain.robinhood.com/address/0x9355657721bf54385d22Ce3f64F287045f6b859A) |
| `MockFeed` NVDA (market 2) | [`0x85cC8f0c298A672B0D150a83A30e072f45b3F304`](https://explorer.testnet.chain.robinhood.com/address/0x85cC8f0c298A672B0D150a83A30e072f45b3F304) |
| `MockFeed` AAPL (market 3) | [`0x230e9D6EdB50Fb70f1C2a99BAA6FB48835E260b2`](https://explorer.testnet.chain.robinhood.com/address/0x230e9D6EdB50Fb70f1C2a99BAA6FB48835E260b2) |

Test deployment only: mock collateral and mock price feeds, owner is a testnet-only wallet. Not the mainnet setup.

Security model, trust assumptions, invariants and audits: [SECURITY.md](SECURITY.md).

## Build and test

```sh
forge install OpenZeppelin/openzeppelin-contracts@v5.7.0 foundry-rs/forge-std@v1.16.2 --no-git
forge build
forge test
```

Solidity 0.8.28, Foundry. Dependencies: OpenZeppelin Contracts 5.7.0, forge-std 1.16.2.

## Deploy on Robinhood Chain testnet (chain id 46630)

`script/DeployTestnet.s.sol` deploys `TrnchLsp`, adds the markets and (optionally) schedules slots. The deployer signs
himself (`--ledger`, `--account <keystore name>` or `--interactive`); the script never reads a private key. The
deployer is owner during the script, then proposes the ownership to the Safe, which must call `acceptOwnership()`.

```sh
export LSP_OWNER=<Safe address>
export LSP_USDG=<testnet USDG address>
export LSP_FEE_RECIPIENT=<fee recipient address>
export LSP_SYMBOLS=NVDA,TSLA
export LSP_FEEDS=<NVDA feed>,<TSLA feed>
export LSP_HEARTBEATS=86400,86400
export LSP_BANDS_BPS=3000,3000
export LSP_DEPOSIT_CAPS=10000000000,10000000000   # USDG base units (6 decimals)
export LSP_PER_TX_CAPS=1000000000,1000000000
# optional, applied to every market (unix time, in the future):
# export LSP_SLOT_STARTS=...  LSP_SLOT_EXPIRIES=...

forge script script/DeployTestnet.s.sol:DeployTestnet \
  --rpc-url https://rpc.testnet.chain.robinhood.com \
  --ledger --sender <deployer address> \
  --broadcast --verify \
  --verifier blockscout --verifier-url https://explorer.testnet.chain.robinhood.com/api/
```

Leave out `--broadcast --verify` for a dry run. The script prints every deployed address.

No official testnet USDG or Chainlink stock feed address is published (the mainnet ones have no code on testnet), so
use mocks: set `LSP_MOCKS=1` and `LSP_MOCK_PRICES` (8 decimals, one per market, e.g. `18000000000` = 180 USD) and leave
`LSP_USDG` and `LSP_FEEDS` unset. The script then deploys `MockUSDG` (6 decimals, anyone can mint) and one `MockFeed` per
market (`setPrice` callable by the Safe only). Mocks are refused outside chain 46630 and live in `script/mocks/`, not in
`src/`.

## License

MIT
