// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {TrnchLspToken} from "../src/TrnchLspToken.sol";
import {MockUSDG, MockAggregator, TrnchLspBase} from "./TrnchLsp.t.sol";

/// @dev USDG qui refuse les transferts vers une adresse gelee et rappelle une cible a la reception (reentrance).
contract MockHookUSDG is ERC20 {
    mapping(address => bool) public frozen;
    address public hookTarget;
    bytes public hookData;

    constructor() ERC20("Global Dollar", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function freeze(address a) external {
        frozen[a] = true;
    }

    function setHook(address target, bytes calldata data) external {
        hookTarget = target;
        hookData = data;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!frozen[to], "frozen");
        super._update(from, to, value);
        if (hookTarget != address(0) && to != address(0) && from == hookTarget) {
            // la cible est le coeur : le rappel part du destinataire (reentrance depuis la reception)
            (bool ok, bytes memory ret) = hookTarget.call(hookData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }
}

/// @dev Coffre a la Balancer v4 / Uniswap v4 : comptabilise par difference de solde (sync, puis take).
contract MockVault {
    mapping(address => uint256) public reserve;

    function sync(address token) external {
        reserve[token] = ERC20(token).balanceOf(address(this));
    }

    /// Pretend a recuperer tout ce qui est arrive depuis sync.
    function take(address token, address to) external {
        uint256 delta = ERC20(token).balanceOf(address(this)) - reserve[token];
        reserve[token] += delta;
        ERC20(token).transfer(to, delta);
    }
}

/// @dev Paire a la Uniswap v2 : les reserves suivent les soldes par sync.
contract MockPair {
    uint256 public reserve0;

    function sync(address token) external {
        reserve0 = ERC20(token).balanceOf(address(this));
    }
}

contract TrnchLspRedeemForTest is TrnchLspBase {
    address internal keeper = makeAddr("keeper");

    function _twoHolders() internal returns (uint256 sid) {
        sid = _create();
        _mint(alice, sid, 1000e6);
        TrnchLspToken l = _long(sid);
        vm.prank(alice);
        l.transfer(bob, 400e6);
    }

    function test_RedeemFor_PaysHolderNotCaller() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(85 * P)); // longPayout 0,25
        uint256 ba = usdg.balanceOf(bob);
        uint256 kb = usdg.balanceOf(keeper);
        vm.expectEmit(true, true, true, true, address(lsp));
        emit TrnchLsp.Redeemed(sid, bob, bob, 400e6, 0, 100e6, 0.25e6);
        vm.prank(keeper);
        lsp.redeemFor(sid, bob);
        assertEq(usdg.balanceOf(bob) - ba, 99.75e6);
        assertEq(usdg.balanceOf(keeper), kb);
        assertEq(_long(sid).balanceOf(bob), 0);
        // alice : 600 long + 1000 short
        uint256 aa = usdg.balanceOf(alice);
        vm.prank(keeper);
        lsp.redeemFor(sid, alice);
        assertEq(usdg.balanceOf(alice) - aa, 900e6 - 2.25e6);
        assertEq(usdg.balanceOf(keeper), kb);
        assertEq(lsp.series(sid).collateral, 0);
        assertEq(usdg.balanceOf(address(lsp)), lsp.accruedFees());
    }

    function test_RedeemFor_SameAsRedeem() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(85 * P));
        uint256 snap = vm.snapshotState();
        uint256 before = usdg.balanceOf(alice);
        vm.prank(alice);
        lsp.redeem(sid, 600e6, 1000e6, alice);
        uint256 viaRedeem = usdg.balanceOf(alice) - before;
        uint256 fees1 = lsp.accruedFees();
        uint256 coll1 = lsp.series(sid).collateral;
        vm.revertToState(snap);
        before = usdg.balanceOf(alice);
        vm.prank(stranger);
        lsp.redeemFor(sid, alice);
        assertEq(usdg.balanceOf(alice) - before, viaRedeem);
        assertEq(lsp.accruedFees(), fees1);
        assertEq(lsp.series(sid).collateral, coll1);
    }

    function test_RedeemFor_RoundingFlooredAndDust() public {
        uint256 sid = _create();
        _mint(alice, sid, 1e6);
        TrnchLspToken sh = _short(sid);
        vm.prank(alice);
        sh.transfer(bob, 1e6 - 3);
        _settleAt(sid, int256(100 * P)); // 0,5
        // alice : 1e6 long + 3 short ; bob : 1e6-3 short
        vm.prank(keeper);
        lsp.redeemFor(sid, bob);
        (uint256 g,,) = lsp.previewRedeem(sid, 0, 1e6 - 3);
        assertEq(g, 499_998); // floor(999997 x 0,5)
        assertLe(lsp.series(sid).collateral, 1e6);
        assertEq(usdg.balanceOf(keeper), 0);
    }

    /// Une serie annulee se regle au TWAP de l'heure de la proposition (sans frais de reglement) : redeemFor paie
    /// au meme prix que redeem.
    function test_RedeemFor_CancelledSeriesSettledAtTwapNoFee() public {
        uint256 sid = _twoHolders();
        vm.warp(START + 2 days);
        uint64 t = uint64(block.timestamp);
        uint80 g = agg.push(int256(100 * P), t - 2 hours);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        agg.push(int256(100 * P), t + 1800);
        vm.warp(t + 24 hours);
        lsp.executeCancel(sid);
        lsp.settle(sid, g);
        assertEq(lsp.series(sid).longPayout, 500_000);
        uint256 feesBefore = lsp.accruedFees();
        uint256 before = usdg.balanceOf(bob);
        vm.prank(keeper);
        lsp.redeemFor(sid, bob);
        assertEq(usdg.balanceOf(bob) - before, 200e6); // 400 x 0,5
        before = usdg.balanceOf(alice);
        vm.prank(keeper);
        lsp.redeemFor(sid, alice);
        assertEq(usdg.balanceOf(alice) - before, 800e6); // 600 x 0,5 + 1000 x 0,5
        assertEq(usdg.balanceOf(keeper), 0);
        assertEq(lsp.accruedFees(), feesBefore); // pas de frais de reglement
    }

    function test_RedeemFor_RevertsBeforeSettlementAndUnknown() public {
        uint256 sid = _twoHolders();
        vm.prank(keeper);
        vm.expectRevert(TrnchLsp.NotSettled.selector);
        lsp.redeemFor(sid, alice);
        address[] memory hs = new address[](1);
        hs[0] = alice;
        vm.prank(keeper);
        vm.expectRevert(TrnchLsp.NotSettled.selector);
        lsp.redeemForMany(sid, hs);
        vm.expectRevert(TrnchLsp.UnknownSeries.selector);
        lsp.redeemFor(99, alice);
        // tokens intacts
        assertEq(_long(sid).balanceOf(alice), 600e6);
    }

    function test_RedeemFor_ZeroBalanceReverts_ManySkips() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(100 * P));
        vm.prank(keeper);
        vm.expectRevert(TrnchLsp.ZeroAmount.selector);
        lsp.redeemFor(sid, stranger);
        vm.expectRevert(TrnchLsp.ZeroAmount.selector);
        lsp.redeemFor(sid, address(0));
        address[] memory hs = new address[](4);
        (hs[0], hs[1], hs[2], hs[3]) = (stranger, alice, address(0), alice); // alice deux fois : 2e = zero, saute
        uint256 before = usdg.balanceOf(alice);
        vm.prank(keeper);
        lsp.redeemForMany(sid, hs);
        assertGt(usdg.balanceOf(alice), before);
        assertEq(usdg.balanceOf(keeper), 0);
        // deja tout rachete : le lot passe sans rien faire
        vm.prank(keeper);
        lsp.redeemForMany(sid, hs);
    }

    function test_RedeemForMany_BoundsAndPaysEach() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(100 * P));
        vm.expectRevert(TrnchLsp.EmptyBatch.selector);
        lsp.redeemForMany(sid, new address[](0));
        vm.expectRevert(TrnchLsp.BatchTooLarge.selector);
        lsp.redeemForMany(sid, new address[](201));
        address[] memory hs = new address[](2);
        (hs[0], hs[1]) = (alice, bob);
        uint256 a0 = usdg.balanceOf(alice);
        uint256 b0 = usdg.balanceOf(bob);
        vm.prank(keeper);
        lsp.redeemForMany(sid, hs);
        assertEq(usdg.balanceOf(bob) - b0, 200e6 - 0.5e6); // 400 x 0,5 ; frais 0,25 % arrondi haut = 0,5
        assertEq(usdg.balanceOf(alice) - a0, 800e6 - 2e6);
        assertEq(usdg.balanceOf(keeper), 0);
        assertEq(lsp.series(sid).collateral, 0);
    }

    function test_RedeemForMany_MaxBatchOfZeroBalances() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(100 * P));
        address[] memory hs = new address[](200);
        for (uint256 i; i < 200; ++i) {
            hs[i] = address(uint160(0x1000 + i));
        }
        vm.prank(keeper);
        lsp.redeemForMany(sid, hs);
        assertEq(_long(sid).balanceOf(alice), 600e6);
    }

    function test_RedeemFor_NotPausable() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(100 * P));
        vm.prank(owner);
        lsp.setPaused(true);
        vm.prank(keeper);
        lsp.redeemFor(sid, alice);
        assertEq(_short(sid).balanceOf(alice), 0);
    }

    function test_RedeemFor_VaultCannotBeDrained() public {
        uint256 sid = _twoHolders();
        MockVault vault = new MockVault();
        TrnchLspToken l = _long(sid);
        TrnchLspToken sh = _short(sid);
        vm.startPrank(alice);
        l.transfer(address(vault), 600e6);
        sh.transfer(address(vault), 1000e6);
        vm.stopPrank();
        vault.sync(address(l));
        _settleAt(sid, int256(100 * P));
        // PoC : redeemFor(vault) puis take au profit de l'attaquant
        vm.startPrank(keeper);
        vm.expectRevert(TrnchLsp.HolderHasCode.selector);
        lsp.redeemFor(sid, address(vault));
        address[] memory hs = new address[](1);
        hs[0] = address(vault);
        lsp.redeemForMany(sid, hs); // saute sans revert
        vm.stopPrank();
        assertEq(l.balanceOf(address(vault)), 600e6);
        assertEq(sh.balanceOf(address(vault)), 1000e6);
        assertEq(usdg.balanceOf(address(vault)), 0);
        assertEq(usdg.balanceOf(keeper), 0);
        // le coffre redeem lui-meme
        vm.prank(address(vault));
        lsp.redeem(sid, 600e6, 1000e6, address(vault));
        assertGt(usdg.balanceOf(address(vault)), 0);
    }

    function test_RedeemFor_PairRefused() public {
        uint256 sid = _twoHolders();
        MockPair pair = new MockPair();
        TrnchLspToken l = _long(sid);
        vm.prank(alice);
        l.transfer(address(pair), 100e6);
        pair.sync(address(l));
        _settleAt(sid, int256(100 * P));
        vm.prank(keeper);
        vm.expectRevert(TrnchLsp.HolderHasCode.selector);
        lsp.redeemFor(sid, address(pair));
        vm.expectRevert(TrnchLsp.HolderHasCode.selector);
        lsp.redeemFor(sid, address(lsp));
        assertEq(l.balanceOf(address(pair)), 100e6);
        assertEq(pair.reserve0(), 100e6);
    }

    function test_RedeemForMany_200RealHolders() public {
        uint256 sid = _create();
        TrnchLspToken l = _long(sid);
        TrnchLspToken sh = _short(sid);
        _mint(alice, sid, 100_000e6);
        _mint(alice, sid, 100_000e6);
        address[] memory hs = new address[](200);
        for (uint256 i; i < 200; ++i) {
            hs[i] = address(uint160(0x5000 + i));
            vm.startPrank(alice);
            l.transfer(hs[i], 1000e6);
            sh.transfer(hs[i], 1000e6);
            vm.stopPrank();
        }
        _settleAt(sid, int256(100 * P));
        vm.prank(keeper);
        uint256 g0 = gasleft();
        lsp.redeemForMany(sid, hs);
        emit log_named_uint("gas redeemForMany 200 holders", g0 - gasleft());
        for (uint256 i; i < 200; ++i) {
            assertEq(l.balanceOf(hs[i]), 0);
            assertEq(sh.balanceOf(hs[i]), 0);
            assertEq(usdg.balanceOf(hs[i]), 1000e6 - 2.5e6); // 1000 x 1,0 ; frais 0,25 %
        }
        assertEq(usdg.balanceOf(keeper), 0);
        assertEq(lsp.series(sid).collateral, 0);
    }

    function test_RedeemFor_GasVsRedeem() public {
        uint256 sid = _twoHolders();
        _settleAt(sid, int256(100 * P));
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        uint256 g0 = gasleft();
        lsp.redeem(sid, 600e6, 1000e6, alice);
        uint256 gRedeem = g0 - gasleft();
        vm.revertToState(snap);
        vm.prank(keeper);
        g0 = gasleft();
        lsp.redeemFor(sid, alice);
        uint256 gFor = g0 - gasleft();
        emit log_named_uint("gas redeem", gRedeem);
        emit log_named_uint("gas redeemFor", gFor);
        assertGt(gFor, gRedeem);
        assertLt(gFor, gRedeem + 10_000);
    }
}

/// @dev Reentrance et gel USDG, avec un USDG a crochet.
contract TrnchLspRedeemForHookTest is TrnchLspBase {
    MockHookUSDG internal husdg;
    TrnchLsp internal core;
    MockAggregator internal feed;
    uint256 internal sid;
    address internal keeper = makeAddr("keeper");

    function _boot() internal {
        husdg = new MockHookUSDG();
        feed = new MockAggregator();
        core = new TrnchLsp(owner, address(0), address(husdg), feeTo, new address[](0));
        vm.warp(START - 3 days);
        vm.startPrank(owner);
        core.addMarket("NVDA", address(feed), 1 days, 3000, 1_000_000e6, 100_000e6);
        core.scheduleSlots(1, _u64(START), _u64(EXPIRY));
        vm.stopPrank();
        uint80 r = feed.push(int256(100 * P), START - 600);
        husdg.mint(alice, 1_000_000e6);
        husdg.mint(bob, 1_000_000e6);
        vm.prank(alice);
        husdg.approve(address(core), type(uint256).max);
        vm.prank(bob);
        husdg.approve(address(core), type(uint256).max);
        vm.warp(START + 30 minutes + 1);
        sid = core.createSeries(1, 0, r);
        vm.prank(alice);
        core.mint(sid, 1000e6, alice);
        vm.prank(bob);
        core.mint(sid, 1000e6, bob);
        uint80 h = feed.push(int256(100 * P), WS - 10);
        vm.warp(EXPIRY + 1);
        core.settle(sid, h);
    }

    function test_Reentrancy_RedeemForBlocked() public {
        _boot();
        // pendant le paiement a alice, le coeur est rappele (redeemFor de bob, puis redeem)
        husdg.setHook(address(core), abi.encodeCall(TrnchLsp.redeemFor, (sid, bob)));
        vm.prank(keeper);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        core.redeemFor(sid, alice);
        husdg.setHook(address(core), abi.encodeCall(TrnchLsp.redeemForMany, (sid, _one(bob))));
        vm.prank(keeper);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        core.redeemFor(sid, alice);
        // rien n'a ete brule
        assertEq(TrnchLspToken(core.series(sid).longToken).balanceOf(alice), 1000e6);
    }

    function test_FrozenHolder_BatchRevertsSingleCallsWork() public {
        _boot();
        husdg.freeze(alice);
        address[] memory hs = new address[](2);
        (hs[0], hs[1]) = (alice, bob);
        vm.prank(keeper);
        vm.expectRevert(bytes("frozen"));
        core.redeemForMany(sid, hs);
        // atomique : rien n'a ete brule, rien paye
        assertEq(TrnchLspToken(core.series(sid).longToken).balanceOf(bob), 1000e6);
        // repli : appel unique pour le holder non gele
        uint256 before = husdg.balanceOf(bob);
        vm.prank(keeper);
        core.redeemFor(sid, bob);
        assertGt(husdg.balanceOf(bob), before);
    }

    function _one(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }
}
