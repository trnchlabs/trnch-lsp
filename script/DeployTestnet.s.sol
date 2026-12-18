// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {MockUSDG, MockFeed} from "./mocks/TestnetMocks.sol";

/**
 * @title DeployTestnet
 * @notice Deploys TrnchLsp on Robinhood Chain testnet (chain id 46630) and configures the first markets.
 * @dev Signing: the deployer signs himself (`--ledger`, `--account <keystore>` or `--interactive`). This script never
 * reads a private key from the environment.
 *
 * Ownership: `addMarket` and `scheduleSlots` are owner-only, so the deployer is the owner during the script, then
 * starts the two-step transfer to the Safe (`LSP_OWNER`). The Safe must call `acceptOwnership()` to finish.
 *
 * Environment (lists are comma separated, one entry per market, same order):
 *   LSP_OWNER           address that becomes owner
 *   LSP_OPERATOR        optional operator (server key that runs markets and slots), 0 = none; the feeds below are
 *                       approved for it at deployment
 *   LSP_USDG            collateral token (6 decimals)
 *   LSP_FEE_RECIPIENT   fee recipient
 *   LSP_SYMBOLS         market symbols, e.g. NVDA,TSLA
 *   LSP_FEEDS           Chainlink proxy of each market
 *   LSP_HEARTBEATS      max heartbeat in seconds of each feed
 *   LSP_BANDS_BPS       half band of each market in bps (3000 = +/-30 %), 1000 to 9000 (MIN_BAND_BPS, MAX_BAND_BPS)
 *   LSP_DEPOSIT_CAPS    deposit cap of each market, USDG base units (6 decimals)
 *   LSP_PER_ADDRESS_CAPS     per-address cap per series of each market, USDG base units (0 = none)
 * Mocks (no testnet USDG or Chainlink stock feed address is known): set LSP_MOCKS=1 to deploy a MockUSDG (free mint)
 * and one MockFeed per market (price set by the Safe via `setPrice`). Then LSP_USDG and LSP_FEEDS are ignored and
 * LSP_MOCK_PRICES (8 decimals, e.g. 18000000000 = 180 USD, one per market) is required. Chain 46630 only.
 * Optional (applied to every market):
 *   LSP_SLOT_STARTS     unix start times of slots, strictly increasing and in the future
 *   LSP_SLOT_EXPIRIES   unix expiry of each slot, same length
 */
contract DeployTestnet is Script {
    uint256 internal constant TESTNET_CHAIN_ID = 46630;

    struct Params {
        address owner;
        address operator;
        address usdg;
        address feeRecipient;
        bool mocks;
        uint256[] mockPrices;
        string[] symbols;
        address[] feeds;
        uint256[] heartbeats;
        uint256[] bands;
        uint256[] depositCaps;
        uint256[] perAddressCaps;
        uint256[] slotStarts;
        uint256[] slotExpiries;
    }

    function run() external returns (TrnchLsp lsp) {
        require(block.chainid == TESTNET_CHAIN_ID, "DeployTestnet: wrong chain, expected 46630");
        Params memory p = _load();

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        if (p.mocks) {
            p.usdg = address(new MockUSDG());
            console.log("MockUSDG:", p.usdg);
            p.feeds = new address[](p.symbols.length);
            for (uint256 i; i < p.symbols.length; ++i) {
                p.feeds[i] = address(new MockFeed(p.symbols[i], p.owner, int256(p.mockPrices[i])));
                console.log("MockFeed:", p.feeds[i]);
            }
        }
        lsp = new TrnchLsp(deployer, p.operator, p.usdg, p.feeRecipient, p.feeds);
        require(lsp.operator() == p.operator && lsp.feeRecipient() == p.feeRecipient, "constructor arguments");
        console.log("TrnchLsp:", address(lsp));

        uint64[] memory starts = new uint64[](p.slotStarts.length);
        uint64[] memory expiries = new uint64[](p.slotStarts.length);
        for (uint256 i; i < starts.length; ++i) {
            starts[i] = uint64(p.slotStarts[i]);
            expiries[i] = uint64(p.slotExpiries[i]);
        }

        for (uint256 i; i < p.symbols.length; ++i) {
            uint256 id = lsp.addMarket(
                p.symbols[i],
                p.feeds[i],
                uint32(p.heartbeats[i]),
                uint16(p.bands[i]),
                p.depositCaps[i],
                p.perAddressCaps[i]
            );
            console.log("market id:", id);
            console.log("  symbol:", p.symbols[i]);
            console.log("  feed:", p.feeds[i]);
            if (starts.length != 0) lsp.scheduleSlots(id, starts, expiries);
        }

        if (p.owner != deployer) {
            lsp.transferOwnership(p.owner);
            console.log("ownership proposed to:", p.owner);
            console.log("the Safe must now call acceptOwnership() on", address(lsp));
        }
        vm.stopBroadcast();

        console.log("USDG:", p.usdg);
        console.log("fee recipient:", p.feeRecipient);
        console.log("deployer:", deployer);
    }

    function _load() internal view returns (Params memory p) {
        p.owner = vm.envAddress("LSP_OWNER");
        p.operator = vm.envOr("LSP_OPERATOR", address(0));
        p.mocks = vm.envOr("LSP_MOCKS", false);
        if (p.mocks) {
            // Mocks are for the testnet only (also enforced in `run`).
            require(block.chainid == TESTNET_CHAIN_ID, "LSP_MOCKS only on chain 46630");
            p.mockPrices = vm.envUint("LSP_MOCK_PRICES", ",");
        } else {
            p.usdg = vm.envAddress("LSP_USDG");
            p.feeds = vm.envAddress("LSP_FEEDS", ",");
        }
        p.feeRecipient = vm.envAddress("LSP_FEE_RECIPIENT");
        p.symbols = vm.envString("LSP_SYMBOLS", ",");
        p.heartbeats = vm.envUint("LSP_HEARTBEATS", ",");
        p.bands = vm.envUint("LSP_BANDS_BPS", ",");
        p.depositCaps = vm.envUint("LSP_DEPOSIT_CAPS", ",");
        p.perAddressCaps = vm.envUint("LSP_PER_ADDRESS_CAPS", ",");
        p.slotStarts = vm.envOr("LSP_SLOT_STARTS", ",", new uint256[](0));
        p.slotExpiries = vm.envOr("LSP_SLOT_EXPIRIES", ",", new uint256[](0));

        require(p.owner != address(0), "LSP_OWNER is zero");
        uint256 n = p.symbols.length;
        require(n != 0, "no market");
        require(
            (p.mocks ? p.mockPrices.length == n : p.feeds.length == n) && p.heartbeats.length == n
                && p.bands.length == n && p.depositCaps.length == n && p.perAddressCaps.length == n,
            "market lists differ in length"
        );
        require(p.slotStarts.length == p.slotExpiries.length, "slot lists differ in length");
        for (uint256 i; i < n; ++i) {
            require(p.heartbeats[i] <= type(uint32).max && p.bands[i] <= type(uint16).max, "value overflow");
        }
        for (uint256 i; i < p.slotStarts.length; ++i) {
            require(p.slotStarts[i] <= type(uint64).max && p.slotExpiries[i] <= type(uint64).max, "slot overflow");
        }
    }
}
