// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {TrnchLspToken} from "../src/TrnchLspToken.sol";
import {MockUSDG, MockAggregator, TrnchLspBase} from "./TrnchLsp.t.sol";

/**
 * @dev Proxy Chainlink dont plusieurs phases publient en meme temps (migration d'agregateur : l'ancien publie encore
 * apres la bascule, le nouveau publie deja avant). `getRoundData` route par phase comme un AggregatorProxy : toute
 * phase <= `currentPhase` repond. Phase inconnue : revert. Round inconnu d'une phase connue : zeros.
 */
contract OverlapPhaseFeed {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    uint16 public currentPhase = 1;
    mapping(uint16 => R[]) internal _rounds;

    function push(uint16 phase, int256 answer, uint256 updatedAt) external returns (uint80 id) {
        _rounds[phase].push(R(answer, updatedAt));
        id = uint80((uint256(phase) << 64) | _rounds[phase].length);
    }

    function confirmPhase(uint16 p) external {
        currentPhase = p;
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        uint16 p = uint16(id >> 64);
        uint64 n = uint64(id);
        require(p != 0 && p <= currentPhase, "no phase");
        if (n == 0 || n > _rounds[p].length) return (id, 0, 0, 0, 0);
        R memory r = _rounds[p][n - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 n = _rounds[currentPhase].length;
        uint80 id = uint80((uint256(currentPhase) << 64) | n);
        if (n == 0) return (id, 0, 0, 0, id);
        R memory r = _rounds[currentPhase][n - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

/// @dev Agregateur avec lectures de stockage reelles, derriere un proxy qui fait suivre.
contract InnerAggregator {
    mapping(uint256 => int256) public answers;
    mapping(uint256 => uint256) public times;
    uint256 public count;

    function push(int256 a, uint256 t) external returns (uint256 n) {
        n = ++count;
        answers[n] = a;
        times[n] = t;
    }

    function getRoundData(uint80 n) external view returns (uint80, int256, uint256, uint256, uint80) {
        return (n, answers[n], times[n], times[n], n);
    }
}

/// @dev Proxy a une phase qui fait suivre `getRoundData` a `InnerAggregator`.
contract ForwardingProxy {
    InnerAggregator public immutable inner;

    constructor(InnerAggregator i) {
        inner = i;
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(uint16(id >> 64) == 1, "no phase");
        (, int256 a, uint256 s, uint256 u,) = inner.getRoundData(uint80(uint64(id)));
        return (id, a, s, u, id);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint256 n = inner.count();
        return (uint80((1 << 64) | n), inner.answers(n), inner.times(n), inner.times(n), uint80((1 << 64) | n));
    }
}

/// @dev Proxy facon EACAggregatorProxy : appel de haut niveau vers l'agregateur, le revert remonte.
contract NestedProxy {
    MockAggregator public immutable agg;

    constructor(MockAggregator a) {
        agg = a;
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        return agg.getRoundData(id);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return agg.latestRoundData();
    }
}

/// @notice Cas limites des phases Chainlink, du garde de gaz, des fenetres et des plafonds (marche cree par test).
contract TrnchLspPhaseEdgeCasesTest is Test {
    TrnchLsp internal lsp;
    MockUSDG internal usdg;
    address internal owner = makeAddr("owner");
    address internal feeTo = makeAddr("feeTo");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint64 internal constant START = 1796653800; // lundi 2026-12-07 14:30 UTC
    uint64 internal constant EXPIRY = 1797022800; // vendredi 2026-12-11 21:00 UTC
    uint64 internal constant WS = EXPIRY - 1 hours;
    int256 internal constant P = 1e8;

    function setUp() public {
        vm.warp(START - 3 days);
        usdg = new MockUSDG();
        lsp = new TrnchLsp(owner, address(0), address(usdg), feeTo, new address[](0));
        usdg.mint(alice, 10_000_000e6);
        usdg.mint(bob, 10_000_000e6);
        vm.prank(alice);
        usdg.approve(address(lsp), type(uint256).max);
        vm.prank(bob);
        usdg.approve(address(lsp), type(uint256).max);
    }

    function _market(address feed, uint16 band, uint256 cap) internal returns (uint256 mid) {
        uint64[] memory s = new uint64[](1);
        uint64[] memory e = new uint64[](1);
        (s[0], e[0]) = (START, EXPIRY);
        vm.startPrank(owner);
        mid = lsp.addMarket("NVDA", feed, 1 days, band, cap, 0);
        lsp.scheduleSlots(mid, s, e);
        vm.stopPrank();
    }

    function _overlapSeries(uint16 band) internal returns (OverlapPhaseFeed feed, uint256 mid, uint256 sid) {
        feed = new OverlapPhaseFeed();
        mid = _market(address(feed), band, 1_000_000e6);
        uint80 p0Hint = feed.push(1, 100 * P, START - 600);
        vm.warp(START + 30 minutes + 1);
        sid = lsp.createSeries(mid, 0, p0Hint);
    }

    /// Deux phases publient autour de la fenetre : seul le round de la phase la plus recente en vigueur regle.
    function test_OverlappingPhases_OnlyNewestPhaseHintSettles() public {
        (OverlapPhaseFeed feed,, uint256 sid) = _overlapSeries(1000); // bande +/-10 % (MIN_BAND_BPS)
        vm.prank(alice);
        lsp.mint(sid, 100_000e6, alice);

        uint80 hintOld = feed.push(1, 100 * P, WS - 100);
        feed.push(1, 100_40000000, WS + 600);
        feed.push(1, 100_40000000, EXPIRY + 600);
        feed.push(2, 100 * P, WS - 7200);
        uint80 hintNew = feed.push(2, 99_80000000, WS - 50);
        feed.push(2, 99_80000000, EXPIRY + 900);
        feed.confirmPhase(2);

        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, hintOld);
        lsp.settle(sid, hintNew);
        assertEq(lsp.series(sid).settlePrice, uint256(99_80000000));
        assertEq(lsp.series(sid).longPayout, 490_000); // 0.5 + (-0.2 %) / (2 x 10 %)
    }

    /// Meme regle pour le repli : un seul round canonique a l'echeance.
    function test_OverlappingPhases_FallbackUsesSingleCanonicalRound() public {
        (OverlapPhaseFeed feed,, uint256 sid) = _overlapSeries(1000);
        uint80 rOld = feed.push(1, 100_50000000, EXPIRY - 10);
        feed.push(1, 100_50000000, EXPIRY + 600);
        uint80 rNew = feed.push(2, 99_60000000, EXPIRY - 20);
        feed.push(2, 99_60000000, EXPIRY + 700);
        feed.confirmPhase(2);

        vm.warp(uint256(EXPIRY) + 72 hours + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settleFallback(sid, rOld);
        lsp.settleFallback(sid, rNew);
        assertEq(lsp.series(sid).longPayout, 480_000); // 0.5 + (-0.4 %) / (2 x 10 %)
    }

    /// Une phase qui commence dans la fenetre : settle revert quel que soit le hint ; le repli la regle apres 72 h.
    function test_NewPhaseInsideWindow_SettleRevertsFallbackSettles() public {
        (OverlapPhaseFeed feed,, uint256 sid) = _overlapSeries(3000);
        vm.prank(alice);
        lsp.mint(sid, 1_000e6, alice);

        uint80 hintOld = feed.push(1, 100 * P, WS - 100);
        feed.push(1, 101 * P, WS + 1800);
        uint80 new1 = feed.push(2, 100 * P, WS + 600);
        uint80 new2 = feed.push(2, 102 * P, WS + 2400);
        feed.confirmPhase(2);

        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.HintTooLate.selector);
        lsp.settle(sid, new1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, uint80((1 << 64) | 1));
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, hintOld);
        vm.warp(EXPIRY + 72 hours + 1);
        lsp.settleFallback(sid, new2);
        assertEq(lsp.series(sid).settlePrice, uint256(102 * P));
        assertTrue(lsp.series(sid).fallbackUsed);
    }

    /// Derriere un proxy qui fait suivre, aucune limite de gaz ne change le prix de reglement.
    function test_ForwardingProxy_GasLimitNeverChangesPrice() public {
        InnerAggregator inner = new InnerAggregator();
        ForwardingProxy proxy = new ForwardingProxy(inner);
        uint256 mid = _market(address(proxy), 3000, 1_000_000e6);
        inner.push(100 * P, START - 600);
        vm.warp(START + 30 minutes + 1);
        uint256 sid = lsp.createSeries(mid, 0, uint80((1 << 64) | 1));
        uint256 h = inner.push(100 * P, WS - 10);
        inner.push(120 * P, WS + 600);
        inner.push(80 * P, WS + 1200);
        vm.warp(EXPIRY + 1);

        uint256 snap = vm.snapshotState();
        lsp.settle(sid, uint80((1 << 64) | h));
        uint256 honest = lsp.series(sid).settlePrice;
        vm.revertToState(snap);

        uint256 successes;
        for (uint256 g = 30_000; g < 400_000; g += 250) {
            try lsp.settle{gas: g}(sid, uint80((1 << 64) | h)) {
                ++successes;
                assertEq(lsp.series(sid).settlePrice, honest);
                vm.revertToState(snap);
            } catch {}
        }
        assertGt(successes, 0);
    }

    /// Une proposition d'annulation suspend le mint jusqu'a mintClose et ne s'execute jamais apres.
    function test_CancelProposal_SuspendsMintAndNeverExecutesAfterMintClose() public {
        (OverlapPhaseFeed feed,, uint256 sid) = _overlapSeries(3000);
        vm.prank(owner);
        lsp.proposeCancel(sid);

        vm.prank(alice);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 1_000e6, alice);
        vm.warp(block.timestamp + 72 hours + 1);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 1_000e6, alice);

        uint80 h = feed.push(1, 130 * P, WS - 10);
        vm.warp(EXPIRY - 1);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.executeCancel(sid);
        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).longPayout, 1e6);
    }

    /// Un creneau sans fenetre de creation est refuse.
    function test_ScheduleSlots_RejectsSlotWithoutCreateWindow() public {
        OverlapPhaseFeed feed = new OverlapPhaseFeed();
        feed.push(1, 100 * P, START - 600);
        uint64[] memory s = new uint64[](1);
        uint64[] memory e = new uint64[](1);
        (s[0], e[0]) = (START, START + 1 days + 20 minutes);
        vm.startPrank(owner);
        uint256 mid = lsp.addMarket("NVDA", address(feed), 1 days, 3000, 1e12, 0);
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(mid, s, e);
        vm.stopPrank();
    }

    /// Le plafond d'un marche peut etre rempli par un seul acteur, au prix des frais de mint ; le Safe l'ajuste.
    function test_DepositCap_FilledByOneActorCostsMintFee() public {
        (, uint256 mid, uint256 sid) = _overlapSeries(3000);
        uint256 before = usdg.balanceOf(bob);
        vm.prank(bob);
        lsp.mint(sid, 1_000_000e6, bob);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.DepositCapExceeded.selector);
        lsp.mint(sid, 1e6, alice);
        vm.prank(owner);
        lsp.setCaps(mid, 2_000_000e6, 0);
        vm.prank(alice);
        lsp.mint(sid, 1e6, alice);
        vm.warp(EXPIRY - 2 hours - 1);
        vm.prank(bob);
        lsp.recombine(sid, 1_000_000e6, bob);
        assertEq(before - usdg.balanceOf(bob), 2_500e6);
    }

    /// proposeCancel est refuse quand la proposition ne pourrait jamais s'executer.
    function test_ProposeCancel_RefusedWhenNeverExecutable() public {
        (,, uint256 sid) = _overlapSeries(3000);
        vm.warp(EXPIRY - 2 hours - 24 hours + 1);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.proposeCancel(sid);
    }
}

/// @notice Cas limites sur l'etat commun (marche NVDA, creneau lundi -> vendredi, MockAggregator).
contract TrnchLspEdgeCasesTest is TrnchLspBase {
    /// Une proposition d'annulation ancienne ne s'execute pas pres de la fenetre de reglement ; une nouvelle non plus.
    function test_CancelProposal_NotExecutableNearSettlementWindow() public {
        uint256 sid = _create();
        _mint(alice, sid, 10_000e6);
        TrnchLspToken shortTok = _short(sid);
        vm.prank(alice);
        shortTok.transfer(bob, 10_000e6);

        vm.prank(owner);
        lsp.proposeCancel(sid);
        agg.push(125 * int256(P), WS - 10 minutes);
        vm.warp(EXPIRY - 1 minutes);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.executeCancel(sid);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.CancelAlreadyProposed.selector);
        lsp.proposeCancel(sid);

        vm.warp(EXPIRY + 1);
        lsp.settle(sid, uint80(1 << 64 | 2));
        assertGt(lsp.series(sid).longPayout, 900_000);
        uint256 before = usdg.balanceOf(alice);
        vm.prank(alice);
        lsp.redeem(sid, 10_000e6, 0, alice);
        assertGt(usdg.balanceOf(alice) - before, 9_000e6);
    }

    /// Le repli juge la fraicheur comme settle : meme paiement, jamais 0.5 / 0.5 quand un prix valide existe.
    function test_Fallback_KeepsValidPriceLikeSettle() public {
        uint256 sid = _create();
        _mint(alice, sid, 10_000e6);
        uint80 h = agg.push(120 * int256(P), EXPIRY - 1 days - 30 minutes);
        vm.warp(EXPIRY + 72 hours + 1);
        uint256 snap = vm.snapshotState();
        lsp.settle(sid, h);
        uint256 lpSettle = lsp.series(sid).longPayout;
        assertGt(lpSettle, 800_000);
        vm.revertToState(snap);

        vm.prank(bob);
        lsp.settleFallback(sid, h);
        assertEq(lsp.series(sid).longPayout, lpSettle);
        assertEq(lsp.series(sid).settlePrice, 120 * P);
    }

    /// Deux phases qui publient autour de la fenetre : un seul hint valide, celui de la phase la plus recente.
    function test_TwoPhasesReporting_SingleValidHint() public {
        OverlapPhaseFeed f = new OverlapPhaseFeed();
        f.confirmPhase(2);
        vm.startPrank(owner);
        uint256 mid = lsp.addMarket("TSLA", address(f), 1 days, 3000, 1_000_000e6, 0);
        lsp.scheduleSlots(mid, _u64(START), _u64(EXPIRY));
        vm.stopPrank();

        uint80 p0 = f.push(1, 100 * int256(P), START - 600);
        vm.warp(START + 30 minutes + 1);
        uint256 sid = lsp.createSeries(mid, 0, p0);

        uint80 h1 = f.push(1, 110e8, WS - 100);
        f.push(1, 112e8, WS + 50 minutes);
        uint80 h2 = f.push(2, 110e8, WS - 50);
        f.push(2, 118e8, WS + 5 minutes);
        f.push(1, 112e8, EXPIRY + 10);
        f.push(2, 118e8, EXPIRY + 10);

        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, h1);
        lsp.settle(sid, h2);
        assertEq(lsp.series(sid).settlePrice, uint256(110e8 * 300 + 118e8 * 3300) / 3600);
    }

    /// Avec un proxy imbrique et des lectures standard, aucune limite de gaz ne tronque la TWAP.
    function test_NestedProxy_CheapReadsNeverTruncateTwap() public {
        NestedProxy px = new NestedProxy(agg);
        vm.startPrank(owner);
        uint256 mid = lsp.addMarket("AMD", address(px), 1 days, 3000, 1_000_000e6, 0);
        lsp.scheduleSlots(mid, _u64(START), _u64(EXPIRY));
        vm.stopPrank();
        vm.warp(START + 30 minutes + 1);
        uint256 sid = lsp.createSeries(mid, 0, r1);
        uint80 h = agg.push(100e8, WS - 10);
        for (uint256 i; i < 20; ++i) {
            agg.push(int256(101e8 + int256(i) * 1e8), WS + 60 + i * 60);
        }
        vm.warp(EXPIRY + 1);
        uint256 snap = vm.snapshotState();
        lsp.settle(sid, h);
        uint256 canonical = lsp.series(sid).settlePrice;
        vm.revertToState(snap);

        uint256 truncated;
        for (uint256 g = 20_000; g < 400_000; g += 97) {
            (bool ok,) = address(lsp).call{gas: g}(abi.encodeCall(TrnchLsp.settle, (sid, h)));
            if (ok) {
                if (lsp.series(sid).settlePrice != canonical) truncated++;
                vm.revertToState(snap);
            }
        }
        assertEq(truncated, 0);
    }

    /// Un creneau plus court que MIN_SLOT_LENGTH est refuse.
    function test_ScheduleSlots_RejectsSlotShorterThanMinimum() public {
        uint64 s0 = EXPIRY + 7 days;
        uint64 minLen = lsp.MIN_SLOT_LENGTH();
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, _u64(s0), _u64(s0 + minLen - 1));
    }

    /// Une phase qui commence dans la fenetre fait reverter settle (une seule phase par fenetre).
    function test_PhaseStartInsideWindow_RevertsSettle() public {
        uint256 sid = _create();
        uint80 h = agg.push(100e8, WS - 100);
        agg.push(101e8, WS + 1800);
        agg.nextPhase();
        agg.pushTo(2, 100e8, WS + 600);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, h);
    }

    /// Un flux qui brule tout le gaz ne bloque pas une serie : chemin neutre apres 14 jours.
    function test_GasBurningFeed_SettlesNeutralAfterFourteenDays() public {
        uint256 sid = _create();
        _mint(alice, sid, 1_000e6);
        uint80 h = agg.push(100e8, WS - 10);
        agg.setGasBomb(h + 1);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.InsufficientGas.selector);
        lsp.settle{gas: 5_000_000}(sid, h);
        vm.warp(EXPIRY + 14 days + 1);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
        vm.prank(alice);
        lsp.redeem(sid, 1_000e6, 1_000e6, alice);
    }

    /// Le round 0 du repli est refuse (RoundMissing) ; le round en vigueur regle meme avec une phase courante vide.
    function test_FallbackRoundZero_RefusedWhileProxyAnswers() public {
        uint256 sid = _create();
        _mint(alice, sid, 1_000e6);
        uint80 h = agg.push(int256(140 * P), WS - 10);
        vm.warp(EXPIRY + 72 hours + 1);
        agg.nextPhase();

        uint256 snap = vm.snapshotState();
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).longPayout, 1e6);
        vm.revertToState(snap);

        vm.prank(bob);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settleFallback(sid, 0);
        lsp.settleFallback(sid, h);
        assertEq(lsp.series(sid).longPayout, 1e6);
    }

    /// Meme regle quand la phase courante est confirmee avant la fin du delai de repli.
    function test_FallbackRoundZero_RefusedWhenCurrentPhaseEmpty() public {
        uint256 sid = _create();
        _mint(alice, sid, 1000e6);
        uint80 h = agg.push(int256(130 * P), WS - 10);
        agg.nextPhase();
        vm.warp(EXPIRY + 72 hours + 1);

        vm.prank(bob);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settleFallback(sid, 0);
        assertFalse(lsp.series(sid).settled);
        lsp.settleFallback(sid, h);
        assertEq(lsp.series(sid).longPayout, 1e6);
    }

    /// createSeries applique une proposition de frais executable : les frais ne dependent pas de l'appelant.
    function test_CreateSeries_AppliesExecutableFeeProposal() public {
        vm.prank(owner);
        lsp.proposeFees(0, 0, feeTo);
        (,,, uint64 eta) = lsp.pendingFees();
        vm.warp(START + 30 minutes + 1);
        assertGt(block.timestamp, eta);
        vm.prank(stranger);
        uint256 sid = lsp.createSeries(1, 0, r1);
        assertEq(lsp.series(sid).mintFeeBps, 0);
        assertEq(lsp.series(sid).settleFeeBps, 0);
        (uint256 total, uint256 fee) = lsp.previewMint(sid, 100_000e6);
        assertEq(fee, 0);
        assertEq(total, 100_000e6);
    }

    /// Apres son delai, n'importe qui peut appliquer une proposition de frais ; elle n'est alors plus revocable.
    function test_ApplyFees_AnyoneAfterEta() public {
        address other = makeAddr("other");
        vm.prank(owner);
        lsp.proposeFees(25, 25, other);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(stranger);
        lsp.applyFees();
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.NoPendingFees.selector);
        lsp.revokeFees();
        assertEq(lsp.feeRecipient(), other);
    }

    /// Deux creneaux de meme echeance donnent des jetons de meme symbole, a des adresses distinctes.
    function test_SameExpirySlots_ShareTokenSymbol() public {
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(START + 1 hours), _u64(EXPIRY));
        uint256 a = _create();
        vm.warp(START + 1 hours + 30 minutes + 1);
        uint256 b = lsp.createSeries(1, 1, r1);
        assertEq(_long(a).symbol(), _long(b).symbol());
        assertEq(_long(a).name(), _long(b).name());
        assertTrue(address(_long(a)) != address(_long(b)));
    }

    /// Une serie echue non reglee compte dans le plafond du marche jusqu'a son reglement.
    function test_ExpiredUnsettledSeries_HoldsCapUntilSettled() public {
        vm.prank(owner);
        lsp.setCaps(1, 1_000e6, 0);
        uint64 s2 = EXPIRY + 2 days;
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(s2), _u64(s2 + 4 days));
        uint256 a = _create();
        _mint(alice, a, 1_000e6);
        uint80 h = agg.push(int256(100 * P), WS - 10);
        agg.push(int256(100 * P), s2 - 60);
        vm.warp(s2 + 30 minutes + 1);
        uint256 b = lsp.createSeries(1, 1, uint80((uint256(1) << 64) | 3));
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.DepositCapExceeded.selector);
        lsp.mint(b, 1e6, bob);
        lsp.settle(a, h);
        _mint(bob, b, 1e6);
    }

    /// Apres 14 jours sans reglement, le chemin neutre paie 0.5 / 0.5 meme si un prix valide existe.
    function test_SettleNeutral_AfterFourteenDaysIgnoresPrice() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(140 * P), WS - 10);
        vm.warp(EXPIRY + 14 days + 1);
        uint256 snap = vm.snapshotState();
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).longPayout, 1e6);
        vm.revertToState(snap);
        vm.prank(bob);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
    }

    /// Le creneau le plus court, cree au plus tot : une annulation proposee aussitot s'execute.
    function test_ShortestSlot_CancellableRightAfterCreation() public {
        uint64 s0 = EXPIRY + 3 days;
        uint64 e0 = s0 + lsp.MIN_SLOT_LENGTH();
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(s0), _u64(e0));
        uint80 h = agg.push(int256(100 * P), s0 - 60);
        vm.warp(s0 + 30 minutes + 1);
        uint256 sid = lsp.createSeries(1, 1, h);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        assertLe(block.timestamp + lsp.TIMELOCK(), lsp.series(sid).mintClose);
        vm.warp(block.timestamp + lsp.TIMELOCK());
        vm.prank(owner);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }

    /// La creation ferme 27 h avant l'echeance.
    function test_WeeklySeries_CreateClosesTwentySevenHoursBeforeExpiry() public {
        vm.warp(EXPIRY - 1 days - 1);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.createSeries(1, 0, r1);
        vm.warp(EXPIRY - 27 hours);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.createSeries(1, 0, r1);
    }

    /// Une serie hebdomadaire creee a la derniere seconde reste annulable.
    function test_WeeklySeries_CreatedLastSecondCanBeCancelled() public {
        agg.push(int256(100 * P), EXPIRY - 27 hours - 60);
        vm.warp(EXPIRY - 27 hours - 1);
        uint256 sid = lsp.createSeries(1, 0, r1);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(block.timestamp + lsp.TIMELOCK());
        vm.prank(owner);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }
}

/// @notice Cas limites avec un flux a phases multiples et une bande de +/-10 %.
contract TrnchLspPhasedFeedEdgeCasesTest is Test {
    TrnchLsp internal lsp;
    MockUSDG internal usdg;
    OverlapPhaseFeed internal feed;
    address internal owner = makeAddr("owner");
    address internal feeTo = makeAddr("feeTo");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    uint64 internal constant START = 1796653800;
    uint64 internal constant EXPIRY = 1797022800;
    uint64 internal constant WS = EXPIRY - 1 hours;
    int256 internal constant P = 1e8;
    uint80 internal r1;

    function setUp() public {
        vm.warp(START - 3 days);
        usdg = new MockUSDG();
        feed = new OverlapPhaseFeed();
        lsp = new TrnchLsp(owner, address(0), address(usdg), feeTo, new address[](0));
        uint64[] memory s = new uint64[](1);
        uint64[] memory e = new uint64[](1);
        (s[0], e[0]) = (START, EXPIRY);
        vm.startPrank(owner);
        lsp.addMarket("NVDA", address(feed), 1 days, 1000, 1_000_000e6, 0);
        lsp.scheduleSlots(1, s, e);
        vm.stopPrank();
        r1 = feed.push(1, 100 * P, START - 600);
        _fund(alice);
        _fund(bob);
    }

    function _fund(address who) internal {
        usdg.mint(who, 10_000_000e6);
        vm.prank(who);
        usdg.approve(address(lsp), type(uint256).max);
    }

    function _create() internal returns (uint256 sid) {
        vm.warp(START + 30 minutes + 1);
        sid = lsp.createSeries(1, 0, r1);
    }

    function _mint(address who, uint256 sid, uint256 amount) internal {
        vm.prank(who);
        lsp.mint(sid, amount, who);
    }

    /// Une proposition que personne n'execute avant mintClose devient sans effet : la serie se regle au prix.
    function test_CancelProposal_UnexecutedAtMintCloseLetsSeriesSettle() public {
        uint256 sid = _create();
        _mint(alice, sid, 1000e6);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        uint64 proposedAt = uint64(block.timestamp);

        vm.warp(proposedAt + 3 days);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 5000e6, bob);
        vm.warp(proposedAt + 3 days + 1);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 5000e6, bob);

        uint80 h = feed.push(1, 115 * P, WS - 10);
        vm.warp(EXPIRY - 1);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.executeCancel(sid);

        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertFalse(s.cancelled);
        assertEq(s.longPayout, 1e6);
    }

    /// Une proposition revoquee rend le mint et ne s'execute plus.
    function test_RevokeCancel_ResumesMint() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.prank(owner);
        lsp.revokeCancel(sid);
        _mint(bob, sid, 10e6);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.NoPendingCancel.selector);
        lsp.executeCancel(sid);
    }

    /// Deux agregateurs publient autour de la fenetre : le reglement suit la phase la plus recente.
    function test_OverlappingPhases_SettlesOnNewestPhase() public {
        uint256 sid = _create();
        _mint(alice, sid, 1000e6);

        uint80 h1 = feed.push(1, 100 * P, WS - 100);
        feed.push(1, 10400 * P / 100, WS + 600);
        feed.push(1, 104 * P, EXPIRY + 30);
        feed.confirmPhase(2);
        uint80 h2 = feed.push(2, 100 * P, WS - 50);
        feed.push(2, 10200 * P / 100, WS + 1800);

        vm.warp(EXPIRY + 60);
        vm.prank(keeper);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, h1);
        vm.prank(keeper);
        lsp.settle(sid, h2);
        assertEq(lsp.series(sid).settlePrice, uint256(101 * P));
    }

    /// scheduleSlots refuse un creneau trop court et accepte MIN_SLOT_LENGTH.
    function test_ScheduleSlots_AcceptsMinimumLength() public {
        uint64 s2 = EXPIRY + 3 days;
        uint64[] memory s = new uint64[](1);
        uint64[] memory e = new uint64[](1);
        (s[0], e[0]) = (s2, s2 + 1 days + 30 minutes);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, s, e);
        e[0] = s2 + lsp.MIN_SLOT_LENGTH();
        vm.prank(owner);
        lsp.scheduleSlots(1, s, e);
        assertEq(lsp.slotCount(1), 2);
    }

    /// Une proposition de frais revoquee ne peut plus etre appliquee.
    function test_RevokeFees_ClearsProposal() public {
        vm.prank(owner);
        lsp.proposeFees(100, 100, keeper);
        vm.prank(owner);
        lsp.revokeFees();
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(TrnchLsp.NoPendingFees.selector);
        lsp.applyFees();
    }

    /// settleNeutral est le chemin terminal sans condition apres 14 jours.
    function test_SettleNeutral_TerminalPath() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.warp(EXPIRY + 14 days + 1);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
    }

    /// recombine reste ouvert apres l'echeance jusqu'au reglement, sans frais.
    function test_Recombine_OpenAfterExpiryFeeFree() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.warp(EXPIRY + 1);
        uint256 before = usdg.balanceOf(alice);
        vm.prank(alice);
        lsp.recombine(sid, 100e6, alice);
        assertEq(usdg.balanceOf(alice) - before, 100e6);
        assertEq(TrnchLspToken(lsp.series(sid).longToken).totalSupply(), 0);
    }
}
