// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {MockUSDG, MockAggregator} from "./TrnchLsp.t.sol";

/// The operator runs the market schedule on approved feeds; the owner keeps fees, cancellations, feeds and the operator.
contract TrnchLspOperatorTest is Test {
    TrnchLsp internal lsp;
    MockUSDG internal usdg;
    MockAggregator internal agg;
    MockAggregator internal rogue;
    address internal owner = makeAddr("owner");
    address internal op = makeAddr("operator");
    address internal op2 = makeAddr("operator2");
    address internal feeTo = makeAddr("feeTo");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(1_796_000_000);
        usdg = new MockUSDG();
        agg = new MockAggregator();
        rogue = new MockAggregator();
        lsp = new TrnchLsp(owner, op, address(usdg), feeTo, _feeds(address(agg)));
    }

    function _feeds(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    function _one(uint64 a) internal pure returns (uint64[] memory r) {
        r = new uint64[](1);
        r[0] = a;
    }

    function _market(address who, address feed) internal returns (uint256) {
        vm.prank(who);
        return lsp.addMarket("TSLA", feed, 1 days, 3000, 1_000e6, 100e6);
    }

    function test_constructor() public {
        assertEq(lsp.operator(), op);
        assertEq(lsp.owner(), owner);
        assertTrue(lsp.approvedFeed(address(agg)));
        assertFalse(lsp.approvedFeed(address(rogue)));
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        new TrnchLsp(owner, op, address(usdg), feeTo, _feeds(address(0)));
        vm.recordLogs();
        TrnchLsp l = new TrnchLsp(owner, address(0), address(usdg), feeTo, new address[](0));
        assertEq(vm.getRecordedLogs().length, 2); // OwnershipTransferred + FeesApplied, no OperatorSet(0, 0)
        assertEq(l.operator(), address(0));
    }

    function test_operatorRunsTheSchedule() public {
        uint256 id = _market(op, address(agg));
        vm.startPrank(op);
        lsp.scheduleSlots(id, _one(uint64(block.timestamp + 1 days)), _one(uint64(block.timestamp + 3 days)));
        lsp.setCaps(id, 2_000e6, 200e6);
        lsp.setBand(id, 2000);
        lsp.setPaused(true);
        lsp.setPaused(false);
        vm.stopPrank();
        assertEq(lsp.marketCount(), 1);
        assertFalse(lsp.isPaused());
    }

    function test_operatorNeedsAnApprovedFeed() public {
        vm.prank(op);
        vm.expectRevert(TrnchLsp.FeedNotApproved.selector);
        lsp.addMarket("TSLA", address(rogue), 1 days, 3000, 1_000e6, 0);
        _market(owner, address(rogue)); // the owner lists any feed
        vm.prank(owner);
        lsp.setFeedApproved(address(rogue), true);
        _market(op, address(rogue));
        vm.prank(owner);
        lsp.setFeedApproved(address(agg), false);
        vm.prank(op);
        vm.expectRevert(TrnchLsp.FeedNotApproved.selector);
        lsp.addMarket("NVDA", address(agg), 1 days, 3000, 1_000e6, 0);
    }

    function test_onlyOwnerApprovesFeeds() public {
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.setFeedApproved(address(rogue), true);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.setFeedApproved(address(0), true);
    }

    function test_operatorCannotTouchOwnerPowers() public {
        vm.startPrank(op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.proposeFees(10, 10, op);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.revokeFees();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.proposeCancel(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.revokeCancel(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.setOperator(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, op));
        lsp.transferOwnership(op);
        vm.stopPrank();
    }

    function test_strangerIsRefused() public {
        vm.startPrank(stranger);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.addMarket("TSLA", address(agg), 1 days, 3000, 1_000e6, 0);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.setPaused(true);
        vm.stopPrank();
    }

    function test_ownerPauseHoldsAgainstTheOperator() public {
        vm.prank(owner);
        lsp.setPaused(true);
        assertTrue(lsp.ownerPaused());
        vm.startPrank(op);
        vm.expectRevert(TrnchLsp.OwnerPaused.selector);
        lsp.setPaused(false);
        vm.expectRevert(TrnchLsp.OwnerPaused.selector);
        lsp.setPaused(true);
        vm.stopPrank();
        vm.prank(owner);
        lsp.setPaused(false);
        assertFalse(lsp.ownerPaused());
        vm.prank(op);
        lsp.setPaused(true);
        assertTrue(lsp.isPaused());
        assertFalse(lsp.ownerPaused());
        vm.prank(owner);
        lsp.setPaused(false); // the owner lifts an operator pause
        assertFalse(lsp.isPaused());
    }

    function test_slotHorizon() public {
        uint256 id = _market(op, address(agg));
        uint64 h = lsp.MAX_SCHEDULE_HORIZON();
        uint64 nowTs = uint64(block.timestamp);
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(id, _one(nowTs + h - 1 days), _one(nowTs + h + 1));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(id, _one(type(uint64).max - 10 days), _one(type(uint64).max - 1));
        vm.prank(op);
        lsp.scheduleSlots(id, _one(nowTs + h - 3 days), _one(nowTs + h));
    }

    function test_rotateAndCutTheOperator() public {
        uint256 id = _market(owner, address(agg));
        vm.prank(owner);
        lsp.setOperator(op2);
        vm.prank(op);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.setCaps(id, 1, 1);
        vm.prank(op2);
        lsp.setCaps(id, 1, 1);
        vm.prank(owner);
        lsp.setOperator(address(0));
        vm.prank(op2);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.setCaps(id, 2, 2);
    }

    function test_operatorSurvivesOwnershipTransfer() public {
        vm.prank(owner);
        lsp.transferOwnership(op2);
        vm.prank(op2);
        lsp.acceptOwnership();
        assertEq(lsp.owner(), op2);
        assertEq(lsp.operator(), op);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.setPaused(true);
    }

    function testFuzz_modifier(address caller) public {
        vm.assume(caller != owner && caller != op);
        vm.prank(caller);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.setPaused(true);
    }
}
