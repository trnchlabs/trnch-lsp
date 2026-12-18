// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {TrnchLspToken} from "../src/TrnchLspToken.sol";
import {MockUSDG, MockFeed} from "../script/mocks/TestnetMocks.sol";

/**
 * @notice Replays real Chainlink rounds (test/data/replay-<SYMBOL>.json, produced by script/replay/fetch.js) through
 * TrnchLsp: every round is pushed into a MockFeed at its real timestamp, series are created / minted / settled /
 * redeemed at the right moments, and every outcome is compared with values recomputed here from the raw data.
 */
contract ReplayTest is Test {
    struct Pt {
        uint256 answer; // alphabetical order: required by vm.parseJson
        uint256 t;
    }

    struct Mk {
        uint8 sym;
        uint16 band;
        MockFeed feed;
        uint256 id;
    }

    struct Plan {
        uint8 mk;
        uint32 slot;
        uint64 start;
        uint64 expiry;
        uint256 sid;
        uint256 a; // alice mints a pairs, gives the Shorts to bob
        uint256 b; // bob mints b pairs, gives the Longs to alice
        uint256 c; // carol mints c pairs late, recombines r of them
        uint256 r;
        uint256 settleDelay;
        uint256 p0;
        uint256 pMin;
        uint256 pMax;
        uint256 price;
        uint256 lp;
        uint256 grossPaid;
        uint256 netPaid;
        uint256 redeemFees;
        uint256 mintFees;
        uint256 dust;
    }

    struct Ev {
        uint256 key;
        uint8 kind;
        uint32 a;
        uint32 b;
    }

    uint8 constant K_DEPLOY = 0;
    uint8 constant K_PUSH = 1;
    uint8 constant K_SETUP = 2;
    uint8 constant K_CREATE = 3;
    uint8 constant K_MINT = 4;
    uint8 constant K_MINT_LATE = 5;
    uint8 constant K_MINT_CLOSED = 6;
    uint8 constant K_RECOMB = 7;
    uint8 constant K_EARLY = 8;
    uint8 constant K_SETTLE = 9;
    uint8 constant K_REDEEM = 10;

    string[3] internal SYMS = ["TSLA", "NVDA", "AAPL"];

    MockUSDG internal usdg;
    TrnchLsp internal lsp;
    address internal feeRecipient = address(0xFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA201);

    Pt[][3] internal data;
    Mk[] internal mks;
    Plan[] internal plans;
    uint256 internal tFirst; // latest first data point of the three symbols: all feeds are live from there
    uint256 internal tLast; // last data point of any symbol
    uint256 internal s0; // start of the first slot

    // global tallies
    uint256 internal nSettled;
    uint256 internal totalMintFees;
    uint256 internal totalRedeemFees;
    uint256 internal totalDust;
    uint256 internal maxDust;
    uint256[3] internal branches; // long_all, short_all, partial

    // ------------------------------------------------------------------------------------------------------------
    // Entry points
    // ------------------------------------------------------------------------------------------------------------

    /// @dev 6 markets: TSLA, NVDA, AAPL at band 5000 bps and the same at 3000 bps.
    function test_replay_week_bands5000and3000() public {
        vm.pauseGasMetering();
        uint8[] memory syms = new uint8[](6);
        uint16[] memory bands = new uint16[](6);
        for (uint8 i; i < 6; ++i) {
            syms[i] = i % 3;
            bands[i] = i < 3 ? 5000 : 3000;
        }
        _run(syms, bands);
    }

    /// @dev Extra: the narrowest band (10 %, MIN_BAND_BPS) so that the clamp branches (all Long / all Short) show up on real data.
    function test_replay_week_bandMin() public {
        vm.pauseGasMetering();
        uint8[] memory syms = new uint8[](3);
        uint16[] memory bands = new uint16[](3);
        for (uint8 i; i < 3; ++i) {
            syms[i] = i;
            bands[i] = 1000;
        }
        _run(syms, bands);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Driver
    // ------------------------------------------------------------------------------------------------------------

    function _run(uint8[] memory syms, uint16[] memory bands) internal {
        _loadData();
        for (uint256 i; i < syms.length; ++i) {
            mks.push(Mk(syms[i], bands[i], MockFeed(address(0)), 0));
        }
        _buildPlans();
        Ev[] memory evs = _buildEvents();
        _sort(evs);

        for (uint256 i; i < evs.length; ++i) {
            Ev memory e = evs[i];
            vm.warp(e.key / 100);
            _dispatch(e);
        }

        _finalChecks();
    }

    function _dispatch(Ev memory e) internal {
        if (e.kind == K_DEPLOY) _deploy(uint8(e.a));
        else if (e.kind == K_PUSH) _push(e.a, e.b);
        else if (e.kind == K_SETUP) _setup();
        else if (e.kind == K_CREATE) _create(e.a);
        else if (e.kind == K_MINT) _mintMain(e.a);
        else if (e.kind == K_MINT_LATE) _mintLate(e.a);
        else if (e.kind == K_MINT_CLOSED) _mintClosedCheck(e.a);
        else if (e.kind == K_RECOMB) _recombine(e.a);
        else if (e.kind == K_EARLY) _settleEarlyCheck(e.a);
        else if (e.kind == K_SETTLE) _settle(e.a);
        else if (e.kind == K_REDEEM) _redeem(e.a);
        else revert("bad kind");
        if (e.kind >= K_MINT) _solvent();
    }

    // ------------------------------------------------------------------------------------------------------------
    // Data
    // ------------------------------------------------------------------------------------------------------------

    function _loadData() internal {
        for (uint256 s; s < 3; ++s) {
            string memory json = vm.readFile(string.concat("test/data/replay-", SYMS[s], ".json"));
            Pt[] memory pts = abi.decode(vm.parseJson(json), (Pt[]));
            require(pts.length >= 2, "no data");
            for (uint256 j; j < pts.length; ++j) {
                if (j != 0) require(pts[j].t >= pts[j - 1].t, "unsorted");
                require(pts[j].answer > 0, "bad answer");
                data[s].push(pts[j]);
            }
            uint256 first = pts[0].t;
            uint256 last = pts[pts.length - 1].t;
            if (first > tFirst) tFirst = first;
            if (last > tLast) tLast = last;
        }
        s0 = tFirst + 1 hours;
    }

    /// @dev Slot sets (identical for every market): A = 2 day slots from s0, B = 28 h 30 min (MIN_SLOT_LENGTH) slots
    /// from s0, C = 2 day slots offset by 21 h. Only slots that expire inside the data range are kept.
    function _buildPlans() internal {
        uint256 minLen = uint256(lsp_minSlot());
        for (uint8 m; m < mks.length; ++m) {
            uint256 n;
            uint64[] memory starts = new uint64[](16);
            uint64[] memory exps = new uint64[](16);
            n = _addSet(starts, exps, n, s0, 2 days, 3);
            n = _addSet(starts, exps, n, s0, minLen, 5);
            n = _addSet(starts, exps, n, s0 + 21 hours, 2 days, 3);
            // sort by (start, expiry), strictly increasing as required by scheduleSlots
            for (uint256 i = 1; i < n; ++i) {
                uint64 ks = starts[i];
                uint64 ke = exps[i];
                uint256 j = i;
                while (j > 0 && (starts[j - 1] > ks || (starts[j - 1] == ks && exps[j - 1] > ke))) {
                    starts[j] = starts[j - 1];
                    exps[j] = exps[j - 1];
                    --j;
                }
                starts[j] = ks;
                exps[j] = ke;
            }
            for (uint256 i; i < n; ++i) {
                uint256 k = plans.length;
                Plan storage p = plans.push();
                p.mk = m;
                p.slot = uint32(i);
                p.start = starts[i];
                p.expiry = exps[i];
                // amounts: deliberately not round, so that fee and payout rounding is exercised
                p.a = 1_000_000_000 + (k * 7_654_321) % 900_000_000 + 13;
                p.b = 500_000_000 + (k * 3_333_337) % 700_000_000 + 7;
                p.c = 777_000_000 + (k * 31_337) % 99_999_999 + 1;
                p.r = p.c / 3 + 1;
                p.settleDelay = k % 2 == 0 ? 1 : 2 hours + (k % 5) * 600;
            }
        }
    }

    function lsp_minSlot() internal pure returns (uint64) {
        return 30 minutes + (24 hours + 2 hours + 1 hours) + 1 hours; // MIN_SLOT_LENGTH, asserted in _setup
    }

    function _addSet(uint64[] memory starts, uint64[] memory exps, uint256 n, uint256 from, uint256 len, uint256 count)
        internal
        view
        returns (uint256)
    {
        for (uint256 k; k < count; ++k) {
            uint256 st = from + k * len;
            uint256 ex = st + len;
            if (ex > tLast) break;
            starts[n] = uint64(st);
            exps[n] = uint64(ex);
            ++n;
        }
        return n;
    }

    function _buildEvents() internal view returns (Ev[] memory evs) {
        uint256 cnt = 4 + 1;
        for (uint256 m; m < mks.length; ++m) {
            cnt += data[mks[m].sym].length - 1;
        }
        cnt += plans.length * 9;
        evs = new Ev[](cnt);
        uint256 n;
        for (uint8 s; s < 3; ++s) {
            evs[n++] = Ev(data[s][0].t * 100 + K_DEPLOY, K_DEPLOY, s, 0);
        }
        evs[n++] = Ev(tFirst * 100 + K_SETUP, K_SETUP, 0, 0);
        for (uint32 m; m < mks.length; ++m) {
            Pt[] storage d = data[mks[m].sym];
            for (uint32 j = 1; j < d.length; ++j) {
                evs[n++] = Ev(d[j].t * 100 + K_PUSH, K_PUSH, m, j);
            }
        }
        for (uint32 i; i < plans.length; ++i) {
            Plan storage p = plans[i];
            uint256 mintClose = p.expiry - 2 hours;
            evs[n++] = Ev((p.start + 30 minutes + 1) * 100 + K_CREATE, K_CREATE, i, 0);
            evs[n++] = Ev((p.start + 30 minutes + 61) * 100 + K_MINT, K_MINT, i, 0);
            evs[n++] = Ev((mintClose - 1) * 100 + K_MINT_LATE, K_MINT_LATE, i, 0);
            evs[n++] = Ev(mintClose * 100 + K_MINT_CLOSED, K_MINT_CLOSED, i, 0);
            evs[n++] = Ev((mintClose + 10) * 100 + K_RECOMB, K_RECOMB, i, 0);
            evs[n++] = Ev(uint256(p.expiry) * 100 + K_EARLY, K_EARLY, i, 0);
            evs[n++] = Ev((p.expiry + p.settleDelay) * 100 + K_SETTLE, K_SETTLE, i, 0);
            evs[n++] = Ev((p.expiry + p.settleDelay + 60) * 100 + K_REDEEM, K_REDEEM, i, 0);
        }
        assembly {
            mstore(evs, n)
        }
    }

    function _sort(Ev[] memory evs) internal pure {
        for (uint256 i = 1; i < evs.length; ++i) {
            Ev memory cur = evs[i];
            uint256 j = i;
            while (j > 0 && evs[j - 1].key > cur.key) {
                evs[j] = evs[j - 1];
                --j;
            }
            evs[j] = cur;
        }
    }

    // ------------------------------------------------------------------------------------------------------------
    // Chain actions
    // ------------------------------------------------------------------------------------------------------------

    function _deploy(uint8 sym) internal {
        if (address(usdg) == address(0)) {
            usdg = new MockUSDG();
            lsp = new TrnchLsp(address(this), address(0), address(usdg), feeRecipient, new address[](0));
            assertEq(lsp.MIN_SLOT_LENGTH(), lsp_minSlot(), "MIN_SLOT_LENGTH");
        }
        for (uint256 m; m < mks.length; ++m) {
            if (mks[m].sym == sym) mks[m].feed = new MockFeed(SYMS[sym], address(this), int256(data[sym][0].answer));
        }
    }

    function _push(uint32 m, uint32 j) internal {
        Mk storage k = mks[m];
        k.feed.setPrice(int256(data[k.sym][j].answer));
        // mock round n is data point n - 1: the hint arithmetic below relies on it
        (uint80 id,,,,) = k.feed.latestRoundData();
        require(uint64(id) == uint64(j) + 1, "round numbering");
    }

    function _setup() internal {
        for (uint256 m; m < mks.length; ++m) {
            Mk storage k = mks[m];
            k.id = lsp.addMarket(SYMS[k.sym], address(k.feed), 7 days, k.band, 1e12, 1e12);
        }
        for (uint8 m; m < mks.length; ++m) {
            uint256 n;
            for (uint256 i; i < plans.length; ++i) {
                if (plans[i].mk == m) ++n;
            }
            uint64[] memory st = new uint64[](n);
            uint64[] memory ex = new uint64[](n);
            uint256 q;
            for (uint256 i; i < plans.length; ++i) {
                if (plans[i].mk != m) continue;
                require(plans[i].slot == q, "slot order");
                st[q] = plans[i].start;
                ex[q] = plans[i].expiry;
                ++q;
            }
            lsp.scheduleSlots(mks[m].id, st, ex);
        }
    }

    function _create(uint32 i) internal {
        Plan storage p = plans[i];
        Mk storage k = mks[p.mk];
        // expected values, from the raw data only
        p.p0 = _twap(k.sym, p.start, p.start + 30 minutes);
        p.pMin = p.p0 * (10_000 - k.band) / 10_000;
        p.pMax = p.p0 * (10_000 + k.band) / 10_000;

        uint80 hint = _hint(k.sym, p.start);
        _wrongHints(p, k, hint);
        p.sid = lsp.createSeries(k.id, p.slot, hint);

        TrnchLsp.Series memory s = lsp.series(p.sid);
        assertEq(s.p0, p.p0, "p0");
        assertEq(s.pMin, p.pMin, "pMin");
        assertEq(s.pMax, p.pMax, "pMax");
        assertEq(s.expiry, p.expiry, "expiry");
        assertEq(s.mintClose, p.expiry - 2 hours, "mintClose");
    }

    /// @dev Only the round in force at the slot start is accepted: the round before it and the round after it revert.
    function _wrongHints(Plan storage p, Mk storage k, uint80 hint) internal {
        uint256 j = _idx(k.sym, p.start);
        if (j >= 1) {
            vm.expectRevert(TrnchLsp.HintTooEarly.selector);
            lsp.createSeries(k.id, p.slot, hint - 1);
        }
        if (j + 1 < data[k.sym].length) {
            if (data[k.sym][j + 1].t <= block.timestamp) vm.expectRevert(TrnchLsp.HintTooLate.selector);
            else vm.expectRevert(TrnchLsp.RoundMissing.selector);
            lsp.createSeries(k.id, p.slot, hint + 1);
        }
    }

    function _mintMain(uint32 i) internal {
        Plan storage p = plans[i];
        TrnchLsp.Series memory s = lsp.series(p.sid);
        _mint(alice, p, p.a);
        vm.prank(alice);
        TrnchLspToken(s.shortToken).transfer(bob, p.a);
        _mint(bob, p, p.b);
        vm.prank(bob);
        TrnchLspToken(s.longToken).transfer(alice, p.b);
    }

    function _mint(address u, Plan storage p, uint256 amount) internal {
        uint256 fee = (amount * 25 + 9999) / 10_000;
        (uint256 total, uint256 f) = lsp.previewMint(p.sid, amount);
        assertEq(total, amount + fee, "previewMint total");
        assertEq(f, fee, "previewMint fee");
        uint256 before = usdg.balanceOf(u);
        usdg.mint(u, total);
        vm.startPrank(u);
        usdg.approve(address(lsp), total);
        lsp.mint(p.sid, amount, u);
        vm.stopPrank();
        assertEq(usdg.balanceOf(u), before, "mint spent exactly amount + fee");
        p.mintFees += fee;
        totalMintFees += fee;
    }

    function _mintLate(uint32 i) internal {
        Plan storage p = plans[i];
        _mint(carol, p, p.c);
    }

    function _mintClosedCheck(uint32 i) internal {
        Plan storage p = plans[i];
        usdg.mint(carol, 2e6);
        vm.startPrank(carol);
        usdg.approve(address(lsp), 2e6);
        vm.expectRevert(TrnchLsp.MintClosed.selector);
        lsp.mint(p.sid, 1e6, carol);
        vm.stopPrank();
        vm.prank(carol);
        usdg.transfer(address(0xdead), 2e6);
    }

    function _recombine(uint32 i) internal {
        Plan storage p = plans[i];
        uint256 before = usdg.balanceOf(carol);
        vm.prank(carol);
        lsp.recombine(p.sid, p.r, carol);
        assertEq(usdg.balanceOf(carol) - before, p.r, "recombine returns exactly r");
    }

    function _settleEarlyCheck(uint32 i) internal {
        Plan storage p = plans[i];
        Mk storage k = mks[p.mk];
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.settle(p.sid, _hint(k.sym, p.expiry - 1 hours));
        vm.expectRevert(TrnchLsp.NotSettled.selector);
        vm.prank(alice);
        lsp.redeem(p.sid, 1, 0, alice);
    }

    function _settle(uint32 i) internal {
        Plan storage p = plans[i];
        Mk storage k = mks[p.mk];
        uint256 expPrice = _twap(k.sym, p.expiry - 1 hours, p.expiry);
        uint256 expLp = _payout(expPrice, p.pMin, p.pMax);

        lsp.settle(p.sid, _hint(k.sym, p.expiry - 1 hours));

        TrnchLsp.Series memory s = lsp.series(p.sid);
        assertTrue(s.settled, "settled");
        assertFalse(s.fallbackUsed, "no fallback");
        assertEq(s.settlePrice, expPrice, "settle price");
        assertEq(s.longPayout, expLp, "long payout");
        assertEq(lsp.payoutAt(expPrice, s.pMin, s.pMax), expLp, "payoutAt");
        p.price = expPrice;
        p.lp = expLp;
        ++nSettled;
        if (expLp == 1e6) ++branches[0];
        else if (expLp == 0) ++branches[1];
        else ++branches[2];
    }

    function _redeem(uint32 i) internal {
        Plan storage p = plans[i];
        uint256 lAll = p.a + p.b;
        uint256 cRem = p.c - p.r;
        uint256 collateral = lAll + cRem;
        assertEq(lsp.series(p.sid).collateral, collateral, "collateral before redeem");

        (uint256 g1, uint256 n1) = _redeemOne(alice, p, lAll, 0);
        (uint256 g2, uint256 n2) = _redeemOne(bob, p, 0, lAll);
        (uint256 g3, uint256 n3) = _redeemOne(carol, p, cRem, cRem);

        p.grossPaid = g1 + g2 + g3;
        p.netPaid = n1 + n2 + n3;
        p.redeemFees = p.grossPaid - p.netPaid;
        p.dust = collateral - p.grossPaid;
        assertEq(lsp.series(p.sid).collateral, p.dust, "collateral left = dust");
        assertLe(p.grossPaid, collateral, "paid more than collateral");
        assertLe(p.dust, 4, "dust above the 4 floors of 3 redemptions");
        // users' totals + redeem fees + dust = collateral exactly
        assertEq(p.netPaid + p.redeemFees + p.dust, collateral, "net + fees + dust = collateral");

        totalRedeemFees += p.redeemFees;
        totalDust += p.dust;
        if (p.dust > maxDust) maxDust = p.dust;

        _logSeries(p);
    }

    function _redeemOne(address u, Plan storage p, uint256 longAmt, uint256 shortAmt)
        internal
        returns (uint256 gross, uint256 net)
    {
        // independent expectation
        gross = longAmt * p.lp / 1e6 + shortAmt * (1e6 - p.lp) / 1e6;
        uint256 fee = (gross * 25 + 9999) / 10_000;
        net = gross - fee;

        uint256 before = usdg.balanceOf(u);
        vm.prank(u);
        lsp.redeem(p.sid, longAmt, shortAmt, u);
        assertEq(usdg.balanceOf(u) - before, net, "redeem payout");
    }

    // ------------------------------------------------------------------------------------------------------------
    // Independent oracle maths (raw data only, no MockFeed involved)
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Index of the last data point published at or before `t`.
    function _idx(uint8 sym, uint256 t) internal view returns (uint256 j) {
        Pt[] storage d = data[sym];
        require(d[0].t <= t, "no round before t");
        uint256 lo;
        uint256 hi = d.length - 1;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (d[mid].t <= t) lo = mid;
            else hi = mid - 1;
        }
        return lo;
    }

    function _hint(uint8 sym, uint256 t) internal view returns (uint80) {
        return uint80((uint256(1) << 64) | (_idx(sym, t) + 1));
    }

    /// @dev Time weighted average over [ws, we]: price in force at ws, then every later change up to we.
    function _twap(uint8 sym, uint256 ws, uint256 we) internal view returns (uint256) {
        Pt[] storage d = data[sym];
        uint256 j = _idx(sym, ws);
        uint256 price = d[j].answer;
        uint256 t = ws;
        uint256 sum;
        for (uint256 q = j + 1; q < d.length && d[q].t <= we; ++q) {
            sum += price * (d[q].t - t);
            t = d[q].t;
            price = d[q].answer;
        }
        sum += price * (we - t);
        return sum / (we - ws);
    }

    function _payout(uint256 price, uint256 pMin, uint256 pMax) internal pure returns (uint256) {
        if (price <= pMin) return 0;
        if (price >= pMax) return 1e6;
        return (price - pMin) * 1e6 / (pMax - pMin);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Invariants and reporting
    // ------------------------------------------------------------------------------------------------------------

    function _solvent() internal view {
        uint256 owed = lsp.accruedFees();
        uint256 count = lsp.seriesCount();
        uint256[] memory open = new uint256[](mks.length + 1);
        for (uint256 id = 1; id <= count; ++id) {
            TrnchLsp.Series memory s = lsp.series(id);
            owed += s.collateral;
            if (!s.settled) open[s.marketId] += s.collateral;
        }
        uint256 bal = usdg.balanceOf(address(lsp));
        require(bal >= owed, "INSOLVENT: balance below collateral + fees");
        require(bal == owed, "balance differs from collateral + fees");
        for (uint256 m = 1; m <= mks.length; ++m) {
            require(lsp.marketOf(m).openCollateral == open[m], "openCollateral drift");
        }
    }

    function _finalChecks() internal {
        assertEq(nSettled, plans.length, "every series settled");
        assertEq(lsp.seriesCount(), plans.length, "every series created");
        assertEq(lsp.accruedFees(), totalMintFees + totalRedeemFees, "accrued fees");
        lsp.sweepFees();
        assertEq(usdg.balanceOf(feeRecipient), totalMintFees + totalRedeemFees, "fee recipient");
        assertEq(usdg.balanceOf(address(lsp)), totalDust, "only rounding dust left in the contract");
        for (uint256 m = 1; m <= mks.length; ++m) {
            assertEq(lsp.marketOf(m).openCollateral, 0, "openCollateral zero");
        }
        console.log("-----");
        console.log("series settled:", nSettled);
        console.log("long_all / short_all / partial:", branches[0], branches[1], branches[2]);
        console.log("mint fees, redeem fees (USDG base units):", totalMintFees, totalRedeemFees);
        console.log("rounding dust total / max per series:", totalDust, maxDust);
    }

    function _logSeries(Plan storage p) internal view {
        Mk storage k = mks[p.mk];
        string memory branch = p.lp == 1e6 ? "long_all" : p.lp == 0 ? "short_all" : "partial";
        console.log(
            string.concat(
                SYMS[k.sym],
                " band=",
                vm.toString(k.band),
                " slot=",
                vm.toString(p.slot),
                " len_h=",
                vm.toString((p.expiry - p.start) / 360), // tenths of an hour
                " p0=",
                vm.toString(p.p0),
                " pMin=",
                vm.toString(p.pMin),
                " pMax=",
                vm.toString(p.pMax)
            )
        );
        console.log(
            string.concat(
                "   settle=",
                vm.toString(p.price),
                " longPayout=",
                vm.toString(p.lp),
                " branch=",
                branch,
                " paidNet=",
                vm.toString(p.netPaid),
                " dust=",
                vm.toString(p.dust)
            )
        );
    }
}
