# trnch-lsp

Long Short Pair on stock prices for Robinhood Chain, by trnch.

1 USDG mints 1 Long + 1 Short token for a weekly series. At expiry the pair shares exactly 1 USDG according to the
Chainlink price of the stock against a band set at the start of the series. Fully collateralised: no liquidation, no
funding, the maximum loss of a position is its cost. A Long + Short pair can be recombined into 1 USDG at any time
before settlement.

| Contract | Role | Address |
|----------|------|---------|
| `TrnchLsp` | Markets, series, mint, recombine, settlement, redemption | not deployed |
| `TrnchLspToken` | ERC-20 of each side of a series (6 decimals) | created per series |

Security model, trust assumptions, invariants and audits: [SECURITY.md](SECURITY.md).

## Build and test

```sh
forge install OpenZeppelin/openzeppelin-contracts@v5.7.0 foundry-rs/forge-std@v1.16.2 --no-git
forge build
forge test
```

Solidity 0.8.28, Foundry. Dependencies: OpenZeppelin Contracts 5.7.0, forge-std 1.16.2.

## License

MIT
