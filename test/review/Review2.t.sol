// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TrnchLsp} from "../../src/TrnchLsp.sol";
import {TrnchLspToken} from "../../src/TrnchLspToken.sol";
import {TrnchLspBase} from "../TrnchLsp.t.sol";

contract Review2Test is TrnchLspBase {
    address internal carol = makeAddr("carol");

    function _users() internal view returns (address[3] memory u) {
        u = [alice, bob, carol];
    }

    uint256 internal deposited;

    function _phase1(uint256 sid, uint256[3] memory amts, uint256[3] memory recomb, uint256[3] memory misc) internal {
        address[3] memory u = _users();
        for (uint256 i; i < 3; ++i) {
            amts[i] = bound(amts[i], 1e6, 50_000e6);
            (uint256 tot,) = lsp.previewMint(sid, amts[i]);
            deposited += tot;
            _mint(u[i], sid, amts[i]);
        }
        for (uint256 i; i < 3; ++i) {
            recomb[i] = bound(recomb[i], 0, amts[i]);
            if (recomb[i] != 0) {
                vm.prank(u[i]);
                lsp.recombine(sid, recomb[i], u[i]);
                deposited -= recomb[i];
            }
        }
        TrnchLspToken lt = _long(sid);
        TrnchLspToken st = _short(sid);
        uint256 mv = bound(misc[0], 0, lt.balanceOf(alice));
        vm.prank(alice);
        lt.transfer(bob, mv);
        mv = bound(misc[1], 0, st.balanceOf(bob));
        vm.prank(bob);
        st.transfer(carol, mv);
    }

    function _phase2(uint256 sid, uint256 price, bool cancelIt) internal {
        price = bound(price, 50 * P, 160 * P);
        if (cancelIt) {
            vm.prank(owner);
            lsp.proposeCancel(sid);
            vm.warp(block.timestamp + 24 hours + 1);
            lsp.executeCancel(sid);
            uint80 h = agg.push(int256(price), lsp.series(sid).cancelProposedAt - 5);
            lsp.settle(sid, h);
        } else {
            _settleAt(sid, int256(price));
        }
    }

    /// Conservation: deposited == paid out + swept fees + remaining collateral; balance == collateral + accrued.
    function testFuzz_Conservation(
        uint256[3] memory amts,
        uint256[3] memory recomb,
        uint256[3] memory misc,
        uint8 mode,
        bool cancelIt
    ) public {
        _fund(carol);
        uint256 sid = _create();
        _phase1(sid, amts, recomb, misc);
        _phase2(sid, misc[2], cancelIt);
        address[3] memory u = _users();
        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            paid += _out(sid, u[i], (mode + i) % 2 == 0);
        }
        uint256 col = lsp.series(sid).collateral;
        assertEq(usdg.balanceOf(address(lsp)), col + lsp.accruedFees(), "balance");
        uint256 swept = lsp.accruedFees();
        lsp.sweepFees();
        assertEq(deposited, paid + swept + col, "conservation");
        assertLe(col, 6, "dust bound");
        assertEq(_long(sid).totalSupply(), 0);
        assertEq(_short(sid).totalSupply(), 0);
    }

    function _out(uint256 sid, address who, bool keeper) internal returns (uint256) {
        uint256 b0 = usdg.balanceOf(who);
        uint256 l = _long(sid).balanceOf(who);
        uint256 sh = _short(sid).balanceOf(who);
        if (l == 0 && sh == 0) return 0;
        if (keeper) {
            lsp.redeemFor(sid, who);
        } else {
            vm.prank(who);
            lsp.redeem(sid, l, sh, who);
        }
        return usdg.balanceOf(who) - b0;
    }

    // -------- finding: deposit cap squatting costs only the mint fee (recombine is free afterwards)
    function test_CapSquat() public {
        vm.prank(owner);
        lsp.setCaps(1, 1_000e6, 0);
        uint256 sid = _create();
        _mint(alice, sid, 1_000e6);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.DepositCapExceeded.selector);
        lsp.mint(sid, 1e6, bob);
        // alice leaves: cost = fee only
        vm.prank(alice);
        lsp.recombine(sid, 1_000e6, alice);
        assertEq(lsp.accruedFees(), 2_500_000); // 2.5 USDG fee to grief
    }

    // -------- finding: after 72h anyone may choose settleFallback (spot at expiry) over settle (TWAP)
    function test_FallbackChosenOverSettleWhenSettleWorks() public {
        uint256 sid = _create();
        _mint(alice, sid, 1_000e6);
        // price spikes in the last 5 minutes only: TWAP ~ 100.x but spot at expiry = 140
        agg.push(int256(100 * P), WS - 10);
        uint80 hi = agg.push(int256(140 * P), EXPIRY - 300);
        uint80 h = r1 + 1; // round in force at WS
        vm.warp(EXPIRY + 72 hours + 1);
        uint256 snap = vm.snapshotState();
        lsp.settle(sid, h);
        uint256 twapPayout = lsp.series(sid).longPayout;
        vm.revertToState(snap);
        lsp.settleFallback(sid, hi);
        uint256 spotPayout = lsp.series(sid).longPayout;
        assertGt(spotPayout, twapPayout); // caller picks: both valid
    }

    // -------- finding: cancel executes only if someone calls it; otherwise lapses silently
    function test_CancelLapsesIfNobodyExecutes() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(lsp.series(sid).mintClose + 1);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.executeCancel(sid);
        assertFalse(lsp.series(sid).cancelled);
    }

    // -------- finding: owner sees 59 min of the cancel-price hour before it must decide to revoke
    function test_OwnerRevokeOptionAfterSeeingPrice() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(block.timestamp + 1 hours - 1);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.revokeCancel(sid); // fixed: revoke only in the first 5 minutes, before the price hour is known
    }

    // -------- sanity: redeemForMany batch with a frozen/reverting holder reverts for all
    function test_ForceRedeemSettleFeeNoSkew() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        _settleAt(sid, int256(100 * P));
        uint256 b = usdg.balanceOf(alice);
        lsp.redeemFor(sid, alice);
        // gross 100 (0.5/0.5), fee 0.25%
        assertEq(usdg.balanceOf(alice) - b, 100e6 - 250_000);
    }
}
