// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployTestnet} from "../script/DeployTestnet.s.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {MockUSDG, MockAggregator} from "./TrnchLsp.t.sol";

/// @dev Runs the testnet deploy script against local mocks (no testnet USDG or feed address is published yet).
contract DeployTestnetTest is Test {
    function test_scriptDeploysAndProposesOwnership() public {
        vm.chainId(46630);
        address safe = makeAddr("safe");
        MockUSDG usdg = new MockUSDG();
        MockAggregator f1 = new MockAggregator();
        MockAggregator f2 = new MockAggregator();

        vm.setEnv("LSP_OWNER", vm.toString(safe));
        vm.setEnv("LSP_MOCKS", "false");
        vm.setEnv("LSP_USDG", vm.toString(address(usdg)));
        vm.setEnv("LSP_FEE_RECIPIENT", vm.toString(safe));
        vm.setEnv("LSP_SYMBOLS", "NVDA,TSLA");
        vm.setEnv("LSP_FEEDS", string.concat(vm.toString(address(f1)), ",", vm.toString(address(f2))));
        vm.setEnv("LSP_HEARTBEATS", "86400,86400");
        vm.setEnv("LSP_BANDS_BPS", "3000,3000");
        vm.setEnv("LSP_DEPOSIT_CAPS", "10000000000,10000000000");
        vm.setEnv("LSP_PER_ADDRESS_CAPS", "1000000000,1000000000");
        vm.setEnv("LSP_SLOT_STARTS", vm.toString(block.timestamp + 1 days));
        vm.setEnv("LSP_SLOT_EXPIRIES", vm.toString(block.timestamp + 6 days));

        TrnchLsp lsp = new DeployTestnet().run();

        assertEq(lsp.marketCount(), 2);
        assertEq(lsp.pendingOwner(), safe);
        assertTrue(lsp.owner() != safe);
        vm.prank(safe);
        lsp.acceptOwnership();
        assertEq(lsp.owner(), safe);
    }

    function test_scriptWithMocks() public {
        vm.chainId(46630);
        address safe = makeAddr("safe");
        vm.setEnv("LSP_OWNER", vm.toString(safe));
        vm.setEnv("LSP_MOCKS", "true");
        vm.setEnv("LSP_MOCK_PRICES", "18000000000");
        vm.setEnv("LSP_FEE_RECIPIENT", vm.toString(safe));
        vm.setEnv("LSP_SYMBOLS", "NVDA");
        vm.setEnv("LSP_HEARTBEATS", "86400");
        vm.setEnv("LSP_BANDS_BPS", "3000");
        vm.setEnv("LSP_DEPOSIT_CAPS", "10000000000");
        vm.setEnv("LSP_PER_ADDRESS_CAPS", "1000000000");
        vm.setEnv("LSP_SLOT_STARTS", vm.toString(block.timestamp + 1 days));
        vm.setEnv("LSP_SLOT_EXPIRIES", vm.toString(block.timestamp + 6 days));
        TrnchLsp lsp = new DeployTestnet().run();
        assertEq(lsp.marketCount(), 1);
        assertEq(address(lsp.usdg()) != address(0), true);
    }

    function test_mocksRefusedOffTestnet() public {
        vm.chainId(4663);
        vm.setEnv("LSP_MOCKS", "true");
        DeployTestnet d = new DeployTestnet();
        vm.expectRevert("DeployTestnet: wrong chain, expected 46630");
        d.run();
    }
}
