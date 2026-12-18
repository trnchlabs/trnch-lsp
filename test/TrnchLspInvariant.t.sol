// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {TrnchLspToken} from "../src/TrnchLspToken.sol";
import {MockUSDG, MockAggregator} from "./TrnchLsp.t.sol";
import {MockVault} from "./TrnchLspRedeemFor.t.sol";

/// @dev Acteurs aleatoires : mint, recombine, prix, phases qui se chevauchent, temps, reglement (deux appelants et un
/// hint d'une autre phase), repli (dont le round 0 sur un flux vivant), reglement neutre, annulation (proposition,
/// revocation, execution), frais (proposition, application, expiration), rachat, balayage.
contract LspHandler is Test {
    TrnchLsp internal lsp;
    MockUSDG internal usdg;
    MockAggregator internal agg;
    address[3] internal actors;
    uint256[] public sids;

    uint80[] internal roundIds;
    uint256[] internal roundAts;
    uint16[] internal roundPhases;
    address internal owner;

    mapping(address => uint256) public paidIn;
    mapping(address => uint256) public paidOut;
    uint256 public totalIn;
    uint256 public totalOut;
    bool public mintAfterClose;
    bool public callerMismatch;
    bool public keeperReceived; // vrai si un non-holder recoit de l'USDG d'un redeemFor
    uint256 public redeemForCount;
    address internal keeper;
    MockVault internal vault;
    bool public vaultConverted; // vrai si redeemFor touche un detenteur avec code
    bool public hintMismatch;
    bool public mintWhileCancelPending;
    bool public cancelOutsideWindow;
    bool public secondProposal;
    bool public roundZeroSettled;
    bool public feesAppliedOutsideWindow;
    uint256 public feesAppliedCount;
    uint256 public settledCount;
    uint256 public cancelCount;
    uint256 public neutralCount;
    uint256 public overlapCount;
    bool internal phaseHasRound = true;

    constructor(
        TrnchLsp lsp_,
        MockUSDG usdg_,
        MockAggregator agg_,
        uint256[] memory sids_,
        uint80 firstRound,
        uint256 firstAt,
        address owner_
    ) {
        (lsp, usdg, agg, sids, owner) = (lsp_, usdg_, agg_, sids_, owner_);
        actors = [makeAddr("a0"), makeAddr("a1"), makeAddr("a2")];
        keeper = makeAddr("keeper");
        vault = new MockVault();
        for (uint256 i; i < 3; ++i) {
            usdg.mint(actors[i], 1e15);
            vm.prank(actors[i]);
            usdg.approve(address(lsp), type(uint256).max);
        }
        roundIds.push(firstRound);
        roundAts.push(firstAt);
        roundPhases.push(1);
    }

    function vaultAddr() external view returns (address) {
        return address(vault);
    }

    function actorCount() external pure returns (uint256) {
        return 3;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    function seriesCount() external view returns (uint256) {
        return sids.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % 3];
    }

    function _sid(uint256 seed) internal view returns (uint256) {
        return sids[seed % sids.length];
    }

    function mint(uint256 aSeed, uint256 sSeed, uint256 amount) external {
        address a = _actor(aSeed);
        uint256 sid = _sid(sSeed);
        amount = bound(amount, 1e6, 50_000e6);
        uint256 before = usdg.balanceOf(a);
        (bool pending,,) = lsp.cancelState(sid);
        vm.prank(a);
        try lsp.mint(sid, amount, a) {
            if (block.timestamp >= lsp.series(sid).mintClose) mintAfterClose = true;
            if (pending) mintWhileCancelPending = true;
            uint256 paid = before - usdg.balanceOf(a);
            paidIn[a] += paid;
            totalIn += paid;
        } catch {}
    }

    function recombine(uint256 aSeed, uint256 sSeed, uint256 amount) external {
        address a = _actor(aSeed);
        uint256 sid = _sid(sSeed);
        TrnchLsp.Series memory s = lsp.series(sid);
        uint256 l = TrnchLspToken(s.longToken).balanceOf(a);
        uint256 sh = TrnchLspToken(s.shortToken).balanceOf(a);
        uint256 max = l < sh ? l : sh;
        if (max == 0 || s.settled) return;
        amount = bound(amount, 1, max);
        uint256 before = usdg.balanceOf(a);
        vm.prank(a);
        lsp.recombine(sid, amount, a);
        _out(a, usdg.balanceOf(a) - before);
    }

    function redeem(uint256 aSeed, uint256 sSeed, uint256 lAmt, uint256 sAmt) external {
        address a = _actor(aSeed);
        uint256 sid = _sid(sSeed);
        TrnchLsp.Series memory s = lsp.series(sid);
        if (!s.settled) return;
        lAmt = bound(lAmt, 0, TrnchLspToken(s.longToken).balanceOf(a));
        sAmt = bound(sAmt, 0, TrnchLspToken(s.shortToken).balanceOf(a));
        if (lAmt + sAmt == 0) return;
        uint256 before = usdg.balanceOf(a);
        vm.prank(a);
        lsp.redeem(sid, lAmt, sAmt, a);
        _out(a, usdg.balanceOf(a) - before);
    }

    /// Un appelant quelconque (acteur ou keeper) rachete pour un ou deux holders : seuls les holders listes recoivent
    /// de l'USDG, jamais l'appelant en tant que tel, ni un acteur hors liste, ni le keeper.
    function redeemFor(uint256 cSeed, uint256 hSeed, uint256 sSeed, bool many) external {
        address caller = cSeed % 4 == 3 ? keeper : _actor(cSeed);
        uint256 sid = _sid(sSeed);
        TrnchLsp.Series memory s = lsp.series(sid);
        if (!s.settled) return;
        address h0 = _actor(hSeed);
        address h1 = _actor(hSeed % 3 + 1);
        uint256 vl = TrnchLspToken(s.longToken).balanceOf(address(vault));
        uint256 vs = TrnchLspToken(s.shortToken).balanceOf(address(vault));
        uint256 vu = usdg.balanceOf(address(vault));
        uint256[4] memory before_;
        for (uint256 i; i < 3; ++i) {
            before_[i] = usdg.balanceOf(actors[i]);
        }
        before_[3] = usdg.balanceOf(keeper);
        vm.prank(caller);
        if (many) {
            address[] memory hs = new address[](4);
            (hs[0], hs[1], hs[2], hs[3]) = (h0, h1, address(0), address(vault));
            lsp.redeemForMany(sid, hs);
        } else {
            if (TrnchLspToken(s.longToken).balanceOf(h0) + TrnchLspToken(s.shortToken).balanceOf(h0) == 0) return;
            lsp.redeemFor(sid, h0);
        }
        if (
            TrnchLspToken(s.longToken).balanceOf(address(vault)) != vl
                || TrnchLspToken(s.shortToken).balanceOf(address(vault)) != vs || usdg.balanceOf(address(vault)) != vu
        ) vaultConverted = true;
        redeemForCount++;
        for (uint256 i; i < 3; ++i) {
            uint256 d = usdg.balanceOf(actors[i]) - before_[i];
            bool listed = actors[i] == h0 || (many && actors[i] == h1);
            if (d != 0 && !listed) keeperReceived = true;
            _out(actors[i], d);
        }
        if (usdg.balanceOf(keeper) != before_[3]) keeperReceived = true;
    }

    /// Un acteur depose des jetons dans un contrat : redeemFor ne doit jamais les convertir.
    function parkInVault(uint256 aSeed, uint256 sSeed, uint256 amount) external {
        address a = _actor(aSeed);
        TrnchLsp.Series memory s = lsp.series(_sid(sSeed));
        TrnchLspToken tk = sSeed % 2 == 0 ? TrnchLspToken(s.longToken) : TrnchLspToken(s.shortToken);
        amount = bound(amount, 0, tk.balanceOf(a));
        if (amount == 0) return;
        vm.prank(a);
        tk.transfer(address(vault), amount);
    }

    function pushPrice(uint256 price) external {
        _push(bound(price, 1, 300e8));
    }

    /// Un agregateur plus ancien publie encore apres la bascule : phases qui se chevauchent.
    function pushOldPhase(uint256 pSeed, uint256 price) external {
        uint16 cur = agg.phase();
        if (cur < 2) return;
        uint16 p = uint16(1 + pSeed % (cur - 1));
        roundIds.push(agg.pushTo(p, int256(bound(price, 40e8, 200e8)), block.timestamp));
        roundAts.push(block.timestamp);
        roundPhases.push(p);
        overlapCount++;
    }

    function proposeCancel(uint256 sSeed) external {
        uint256 sid = _sid(sSeed);
        bool before = lsp.series(sid).cancelProposedAt != 0;
        vm.prank(owner);
        try lsp.proposeCancel(sid) {
            if (before) secondProposal = true;
        } catch {}
    }

    function revokeCancel(uint256 sSeed) external {
        vm.prank(owner);
        try lsp.revokeCancel(_sid(sSeed)) {} catch {}
    }

    function executeCancel(uint256 sSeed) external {
        uint256 sid = _sid(sSeed);
        TrnchLsp.Series memory s = lsp.series(sid);
        vm.prank(owner);
        try lsp.executeCancel(sid) {
            uint256 p = s.cancelProposedAt;
            if (block.timestamp < p + 24 hours || block.timestamp > s.mintClose) {
                cancelOutsideWindow = true;
            }
            cancelCount++;
        } catch {}
    }

    function settleNeutral(uint256 sSeed) external {
        uint256 sid = _sid(sSeed);
        TrnchLsp.Series memory s = lsp.series(sid);
        if (s.settled || block.timestamp <= uint256(s.expiry) + 14 days) return;
        lsp.settleNeutral(sid);
        neutralCount++;
    }

    /// Une phase Chainlink n'est jamais vide : nouvelle phase seulement apres au moins un round.
    function newPhase() external {
        if (!phaseHasRound) return;
        agg.nextPhase();
        phaseHasRound = false;
    }

    function warp(uint256 dt, uint256 price) external {
        vm.warp(block.timestamp + bound(dt, 1, 12 hours));
        if (price % 4 != 0) _push(bound(price, 40e8, 200e8));
    }

    /// La derniere serie n'a pas de keeper : seul le chemin neutre la regle.
    function _keeperless(uint256 sid) internal view returns (bool) {
        return sid == sids[sids.length - 1];
    }

    function warpLong(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1 days, 6 days));
    }

    function settle(uint256 sSeed, uint256 aSeed, uint256 bSeed) external {
        uint256 sid = _sid(sSeed);
        if (_keeperless(sid)) return;
        TrnchLsp.Series memory s = lsp.series(sid);
        if (s.settled || (!s.cancelled && block.timestamp <= s.expiry)) return;
        uint256 end = s.cancelled ? s.cancelProposedAt + 1 hours : s.expiry;
        uint80 hint = _hintAt(end - 1 hours);
        uint256 snap = vm.snapshotState();
        vm.prank(_actor(aSeed));
        try lsp.settle(sid, hint) {}
        catch {
            vm.revertToState(snap);
            return;
        }
        TrnchLsp.Series memory first = lsp.series(sid);
        vm.revertToState(snap);
        // tout autre hint (round en vigueur dans une autre phase) doit echouer ou donner le meme prix
        uint80 alt = _altHintAt(end - 1 hours, uint16(bSeed));
        if (alt != hint) {
            try lsp.settle(sid, alt) {
                if (lsp.series(sid).settlePrice != first.settlePrice) hintMismatch = true;
            } catch {}
            vm.revertToState(snap);
        }
        vm.prank(_actor(bSeed % 3 + 1));
        lsp.settle(sid, hint);
        TrnchLsp.Series memory second = lsp.series(sid);
        if (first.settlePrice != second.settlePrice || first.longPayout != second.longPayout) callerMismatch = true;
        settledCount++;
    }

    function settleFallback(uint256 sSeed) external {
        uint256 sid = _sid(sSeed);
        if (_keeperless(sid)) return;
        TrnchLsp.Series memory s = lsp.series(sid);
        uint256 end = s.cancelled ? s.cancelProposedAt + 1 hours : s.expiry;
        if (s.settled || block.timestamp <= end + 72 hours) return;
        lsp.settleFallback(sid, _hintAt(end));
        settledCount++;
    }

    /// Le round 0 ne regle jamais, meme quand le flux repond.
    function settleFallbackRoundZero(uint256 sSeed) external {
        uint256 sid = _sid(sSeed);
        TrnchLsp.Series memory s = lsp.series(sid);
        if (s.settled || block.timestamp <= uint256(s.expiry) + 72 hours) return;
        try lsp.settleFallback(sid, 0) {
            roundZeroSettled = true;
        } catch {}
    }

    function proposeFees(uint256 m, uint256 st) external {
        vm.prank(owner);
        lsp.proposeFees(uint16(bound(m, 0, 100)), uint16(bound(st, 0, 100)), makeAddr("feeTo2"));
    }

    function applyFees() external {
        (,,, uint64 eta) = lsp.pendingFees();
        try lsp.applyFees() {
            if (block.timestamp < eta || block.timestamp > uint256(eta) + 7 days) feesAppliedOutsideWindow = true;
            feesAppliedCount++;
        } catch {}
    }

    function sweep() external {
        if (lsp.accruedFees() != 0) lsp.sweepFees();
    }

    function _push(uint256 price) internal {
        roundIds.push(agg.push(int256(price), block.timestamp));
        roundAts.push(block.timestamp);
        roundPhases.push(agg.phase());
        phaseHasRound = true;
    }

    function _out(address a, uint256 amount) internal {
        paidOut[a] += amount;
        totalOut += amount;
    }

    /// Regle canonique, recalculee independamment : la phase la plus recente dont le round 1 est publie a `t` ou
    /// avant, puis son dernier round publie a `t` ou avant.
    function _hintAt(uint256 t) internal view returns (uint80) {
        uint16 active;
        for (uint256 i; i < roundIds.length; ++i) {
            if (uint64(roundIds[i]) == 1 && roundAts[i] <= t && roundPhases[i] > active) active = roundPhases[i];
        }
        return _lastInPhase(t, active);
    }

    /// Le dernier round publie a `t` ou avant dans une autre phase que la phase canonique (s'il existe).
    function _altHintAt(uint256 t, uint16 seed) internal view returns (uint80) {
        uint16 cur = agg.phase();
        return _lastInPhase(t, uint16(1 + seed % cur));
    }

    function _lastInPhase(uint256 t, uint16 p) internal view returns (uint80) {
        for (uint256 i = roundIds.length; i > 0; --i) {
            if (roundPhases[i - 1] == p && roundAts[i - 1] <= t) return roundIds[i - 1];
        }
        return roundIds[0];
    }
}

/// @dev Invariants du LSP sous sequences aleatoires.
contract TrnchLspInvariantTest is Test {
    TrnchLsp internal lsp;
    MockUSDG internal usdg;
    MockAggregator internal agg;
    LspHandler internal handler;

    uint64 internal constant START = 1796653800;

    function setUp() public {
        vm.warp(START - 1 days);
        usdg = new MockUSDG();
        agg = new MockAggregator();
        address owner = makeAddr("owner");
        lsp = new TrnchLsp(owner, address(0), address(usdg), makeAddr("feeTo"), new address[](0));
        uint64[] memory starts = new uint64[](3);
        uint64[] memory expiries = new uint64[](3);
        (starts[0], starts[1], starts[2]) = (START, START, START + 1 hours);
        (expiries[0], expiries[1], expiries[2]) = (START + 3 days, START + 4 days, START + 3 days + 1 hours);
        vm.startPrank(owner);
        lsp.addMarket("NVDA", address(agg), 1 days, 3000, 400_000e6, 0);
        lsp.scheduleSlots(1, starts, expiries);
        vm.stopPrank();
        uint80 r = agg.push(100e8, START - 60);
        vm.warp(START + 1 hours + 30 minutes + 1);
        uint256[] memory sids = new uint256[](3);
        sids[0] = lsp.createSeries(1, 0, r);
        sids[1] = lsp.createSeries(1, 1, r);
        sids[2] = lsp.createSeries(1, 2, r);
        handler = new LspHandler(lsp, usdg, agg, sids, r, START - 60, owner);
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_Solvency() public view {
        uint256 sum;
        for (uint256 i = 1; i <= lsp.seriesCount(); ++i) {
            sum += lsp.series(i).collateral;
        }
        assertGe(usdg.balanceOf(address(lsp)), sum + lsp.accruedFees(), "USDG >= collateral + frais");
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_PairsAndPayouts() public view {
        for (uint256 i = 1; i <= lsp.seriesCount(); ++i) {
            TrnchLsp.Series memory s = lsp.series(i);
            uint256 l = TrnchLspToken(s.longToken).totalSupply();
            uint256 sh = TrnchLspToken(s.shortToken).totalSupply();
            if (!s.settled) {
                assertEq(l, sh, "supply L == S");
                assertEq(l, s.collateral, "supply == collateral");
            } else {
                assertLe(s.longPayout, 1e6, "longPayout <= 1e6");
                // ce qui reste a payer tient dans le collateral restant
                assertLe(
                    l * s.longPayout / 1e6 + sh * (1e6 - s.longPayout) / 1e6, s.collateral, "paiements <= collateral"
                );
                if (s.settlePrice != 0) assertEq(s.longPayout, lsp.payoutAt(s.settlePrice, s.pMin, s.pMax));
            }
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_NoActorProfitsAlone() public view {
        assertLe(handler.totalOut(), handler.totalIn(), "remboursements <= depots");
        for (uint256 i; i < handler.actorCount(); ++i) {
            address a = handler.actorAt(i);
            assertLe(handler.paidOut(a), handler.paidIn(a), "acteur : sorties <= apports");
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_NoLateMintAndDeterministicSettle() public view {
        assertFalse(handler.mintAfterClose(), "mint apres mintClose");
        assertFalse(handler.callerMismatch(), "reglement depend de l'appelant");
        assertFalse(handler.hintMismatch(), "deux hints valides donnent deux prix");
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_CancelRules() public view {
        assertFalse(handler.mintWhileCancelPending(), "mint pendant une annulation en attente");
        assertFalse(handler.cancelOutsideWindow(), "annulation hors de [p + 24 h, min(p + 72 h, mintClose)]");
        assertFalse(handler.secondProposal(), "deuxieme proposition d'annulation");
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_FallbackAndFeeRules() public view {
        assertFalse(handler.roundZeroSettled(), "le round 0 a regle une serie");
        assertFalse(handler.feesAppliedOutsideWindow(), "frais appliques hors de [eta, eta + 7 j]");
        assertLe(lsp.mintFeeBps(), lsp.MAX_FEE_BPS());
        assertLe(lsp.settleFeeBps(), lsp.MAX_FEE_BPS());
        for (uint256 i = 1; i <= lsp.seriesCount(); ++i) {
            TrnchLsp.Series memory s = lsp.series(i);
            assertLe(s.mintFeeBps, lsp.MAX_FEE_BPS());
            assertLe(s.settleFeeBps, lsp.MAX_FEE_BPS());
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_RedeemForPaysOnlyHolders() public view {
        assertFalse(handler.keeperReceived(), "un non-holder a recu de l'USDG d'un redeemFor");
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 120
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_RedeemForNeverConvertsContracts() public view {
        assertFalse(handler.vaultConverted(), "redeemFor a converti les jetons d'un contrat");
    }

    /// Couverture : l'action redeemFor du handler s'execute vraiment (pas seulement des retours anticipes).
    function test_Handler_RedeemForActuallyRuns() public {
        handler.mint(0, 0, 10_000e6);
        handler.mint(1, 0, 10_000e6);
        handler.parkInVault(0, 0, 1_000e6);
        for (uint256 i; i < 4; ++i) {
            handler.warpLong(6 days);
        }
        handler.settleNeutral(0);
        assertTrue(lsp.series(1).settled);
        handler.redeemFor(0, 1, 0, false);
        handler.redeemFor(3, 0, 0, true);
        assertEq(handler.redeemForCount(), 2);
        assertFalse(handler.keeperReceived());
        assertFalse(handler.vaultConverted());
        assertGt(TrnchLspToken(lsp.series(1).longToken).balanceOf(handler.vaultAddr()), 0);
    }
}
