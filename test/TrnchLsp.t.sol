// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TrnchLsp} from "../src/TrnchLsp.sol";
import {TrnchLspToken} from "../src/TrnchLspToken.sol";

/// @dev USDG simule : 6 decimales, mint libre.
contract MockUSDG is ERC20 {
    constructor() ERC20("Global Dollar", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Jeton a taxe de transfert (1 %), pour verifier la mesure par difference de solde.
contract MockTaxToken is ERC20 {
    constructor() ERC20("Tax", "TAX") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 tax = value / 100;
            super._update(from, address(0), tax);
            value -= tax;
        }
        super._update(from, to, value);
    }
}

/**
 * @dev Agregateur Chainlink simule : phases (roundId = phase << 64 | n), updatedAt libre. Phase inconnue : revert
 * (proxy sans agregateur) ; round inconnu dans une phase connue : zeros (comportement OCR2). `pushTo` publie dans
 * n'importe quelle phase deja connue : plusieurs phases actives en meme temps (ancien agregateur qui publie encore
 * apres la bascule, nouvel agregateur qui publiait avant). `latestRoundData` porte toujours la phase courante.
 */
contract MockAggregator {
    struct R {
        int256 answer;
        uint256 updatedAt;
    }

    uint16 public phase = 1;
    bool public dead;
    uint80 public gasBombId;
    mapping(uint16 => R[]) internal _rounds;

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function push(int256 answer, uint256 updatedAt) external returns (uint80 id) {
        return pushTo(phase, answer, updatedAt);
    }

    function pushTo(uint16 p, int256 answer, uint256 updatedAt) public returns (uint80 id) {
        require(p != 0 && p <= phase, "no phase");
        _rounds[p].push(R(answer, updatedAt));
        id = uint80((uint256(p) << 64) | _rounds[p].length);
    }

    function nextPhase() external {
        phase++;
    }

    function setDead(bool d) external {
        dead = d;
    }

    function setGasBomb(uint80 id) external {
        gasBombId = id;
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!dead, "dead");
        if (id == gasBombId && id != 0) {
            uint256 x;
            while (true) {
                x++;
            }
        }
        uint16 p = uint16(id >> 64);
        uint64 n = uint64(id);
        require(p != 0 && p <= phase, "no phase");
        if (n == 0 || n > _rounds[p].length) return (id, 0, 0, 0, 0);
        R memory r = _rounds[p][n - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!dead, "dead");
        uint256 n = _rounds[phase].length;
        uint80 id = uint80((uint256(phase) << 64) | n);
        if (n == 0) return (id, 0, 0, 0, id);
        R memory r = _rounds[phase][n - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

/// @dev LSP actions : marches, creneaux, series, mint, recombine, reglement TWAP, repli, rachat, annulation, frais, pause.
/// @dev Etat commun : un marche NVDA, un creneau lundi -> vendredi, un round avant l'ouverture.
abstract contract TrnchLspBase is Test {
    TrnchLsp internal lsp;
    MockUSDG internal usdg;
    MockAggregator internal agg;
    address internal owner = makeAddr("owner");
    address internal feeTo = makeAddr("feeTo");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal stranger = makeAddr("stranger");

    /// Lundi 2026-12-07 14:30 UTC (ouverture NYSE) -> vendredi 2026-12-11 21:00 UTC (cloture).
    uint64 internal constant START = 1796653800;
    uint64 internal constant EXPIRY = 1797022800;
    uint64 internal constant WS = EXPIRY - 1 hours;
    uint256 internal constant P = 1e8;
    uint80 internal r1;

    function setUp() public {
        vm.warp(START - 3 days);
        usdg = new MockUSDG();
        agg = new MockAggregator();
        lsp = new TrnchLsp(owner, address(0), address(usdg), feeTo, new address[](0));
        vm.startPrank(owner);
        lsp.addMarket("NVDA", address(agg), 1 days, 3000, 1_000_000e6, 0);
        lsp.scheduleSlots(1, _u64(START), _u64(EXPIRY));
        vm.stopPrank();
        r1 = agg.push(int256(100 * P), START - 600);
        _fund(alice);
        _fund(bob);
    }

    // ---------------------------------------------------------------------------------------------- helpers

    function _u64(uint64 a) internal pure returns (uint64[] memory r) {
        r = new uint64[](1);
        r[0] = a;
    }

    function _u64(uint64 a, uint64 b) internal pure returns (uint64[] memory r) {
        r = new uint64[](2);
        (r[0], r[1]) = (a, b);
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

    /// Prix constant sur toute la fenetre de reglement.
    function _settleAt(uint256 sid, int256 price) internal returns (TrnchLsp.Series memory) {
        uint80 h = agg.push(price, WS - 10);
        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        return lsp.series(sid);
    }

    function _long(uint256 sid) internal view returns (TrnchLspToken) {
        return TrnchLspToken(lsp.series(sid).longToken);
    }

    function _short(uint256 sid) internal view returns (TrnchLspToken) {
        return TrnchLspToken(lsp.series(sid).shortToken);
    }
}

contract TrnchLspTest is TrnchLspBase {
    // ---------------------------------------------------------------------------------------------- construction

    function test_Constructor_Defaults() public view {
        assertEq(lsp.owner(), owner);
        assertEq(address(lsp.usdg()), address(usdg));
        assertEq(lsp.feeRecipient(), feeTo);
        assertEq(lsp.mintFeeBps(), 25);
        assertEq(lsp.settleFeeBps(), 25);
        assertEq(lsp.MAX_FEE_BPS(), 100);
        assertEq(lsp.MAX_ROUNDS(), 200);
    }

    function test_Constructor_Reverts() public {
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        new TrnchLsp(owner, address(0), address(0), feeTo, new address[](0));
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        new TrnchLsp(owner, address(0), address(usdg), address(0), new address[](0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new TrnchLsp(address(0), address(0), address(usdg), feeTo, new address[](0));
        MockAggregator notSix = new MockAggregator();
        vm.expectRevert(TrnchLsp.BadDecimals.selector);
        new TrnchLsp(owner, address(0), address(notSix), feeTo, new address[](0));
    }

    function test_RenounceDisabled_TwoStepOwnership() public {
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.RenounceDisabled.selector);
        lsp.renounceOwnership();
        vm.prank(owner);
        lsp.transferOwnership(bob);
        assertEq(lsp.owner(), owner);
        vm.prank(bob);
        lsp.acceptOwnership();
        assertEq(lsp.owner(), bob);
    }

    // ---------------------------------------------------------------------------------------------- markets

    function test_AddMarket_StoresAndEmits() public {
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.MarketAdded(2, "MSTR", address(agg), 4 days, 5000, 5e6, 1e6);
        vm.prank(owner);
        assertEq(lsp.addMarket("MSTR", address(agg), 4 days, 5000, 5e6, 1e6), 2);
        TrnchLsp.Market memory m = lsp.marketOf(2);
        assertEq(m.symbol, "MSTR");
        assertEq(m.feed, address(agg));
        assertEq(m.heartbeatMax, 4 days);
        assertEq(m.bandBps, 5000);
        assertEq(m.depositCap, 5e6);
        assertEq(m.perAddressCap, 1e6);
        assertEq(lsp.marketCount(), 2);
    }

    function test_AddMarket_Reverts() public {
        vm.prank(stranger);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.addMarket("X", address(agg), 1 days, 3000, 1, 1);
        vm.startPrank(owner);
        vm.expectRevert(TrnchLsp.BadSymbol.selector);
        lsp.addMarket("", address(agg), 1 days, 3000, 1, 1);
        vm.expectRevert(TrnchLsp.BadSymbol.selector);
        lsp.addMarket("ABCDEFGHIJKLMNOPQ", address(agg), 1 days, 3000, 1, 1);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.addMarket("X", address(0), 1 days, 3000, 1, 1);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.addMarket("X", stranger, 1 days, 3000, 1, 1);
        vm.expectRevert(TrnchLsp.BadHeartbeat.selector);
        lsp.addMarket("X", address(agg), 0, 3000, 1, 1);
        vm.expectRevert(TrnchLsp.BadHeartbeat.selector);
        lsp.addMarket("X", address(agg), 7 days + 1, 3000, 1, 1);
        vm.expectRevert(TrnchLsp.BadBand.selector);
        lsp.addMarket("X", address(agg), 1 days, 999, 1, 1);
        vm.expectRevert(TrnchLsp.BadBand.selector);
        lsp.addMarket("X", address(agg), 1 days, 9001, 1, 1);
        lsp.addMarket("X", address(agg), 1 days, 1000, 1, 1);
        lsp.addMarket("Y", address(agg), 7 days, 9000, 1, 1);
        vm.expectRevert(TrnchLsp.BadBand.selector);
        lsp.setBand(1, 9001);
        vm.expectRevert(TrnchLsp.UnknownMarket.selector);
        lsp.setBand(9, 3000);
        vm.expectRevert(TrnchLsp.UnknownMarket.selector);
        lsp.setCaps(9, 1, 1);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------- slots

    function test_ScheduleSlots_Batch() public {
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.SlotsScheduled(1, 1, 2);
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(START, START + 7 days), _u64(EXPIRY + 7 days, EXPIRY + 7 days));
        assertEq(lsp.slotCount(1), 3);
        TrnchLsp.Slot memory s = lsp.slotOf(1, 2);
        assertEq(s.start, START + 7 days);
        assertEq(s.expiry, EXPIRY + 7 days);
    }

    function test_ScheduleSlots_Reverts() public {
        vm.prank(stranger);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(EXPIRY + 7 days));
        vm.startPrank(owner);
        vm.expectRevert(TrnchLsp.UnknownMarket.selector);
        lsp.scheduleSlots(2, _u64(START), _u64(EXPIRY));
        vm.expectRevert(TrnchLsp.EmptyBatch.selector);
        lsp.scheduleSlots(1, new uint64[](0), new uint64[](0));
        vm.expectRevert(TrnchLsp.LengthMismatch.selector);
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(EXPIRY, EXPIRY + 7 days));
        vm.expectRevert(TrnchLsp.BatchTooLarge.selector);
        lsp.scheduleSlots(1, new uint64[](401), new uint64[](401));
        // expiry < start + 30 min + 27 h + 1 h : fenetre de createSeries trop courte
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(START + 8 days));
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(START + 8 days + 270 minutes - 1));
        // debut passe
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, _u64(uint64(block.timestamp)), _u64(EXPIRY + 7 days));
        // doublon du creneau existant
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, _u64(START), _u64(EXPIRY));
        // non croissant dans le lot
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 1));
        lsp.scheduleSlots(1, _u64(START + 7 days, START + 6 days), _u64(EXPIRY + 7 days, EXPIRY + 7 days));
        // meme debut, echeance plus courte que la precedente
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.BadSlot.selector, 0));
        lsp.scheduleSlots(1, _u64(START), _u64(EXPIRY - 1));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------- createSeries

    function test_CreateSeries_SetsRangeTokensFees() public {
        vm.warp(START + 30 minutes + 1);
        vm.expectEmit(true, true, false, false, address(lsp));
        emit TrnchLsp.SeriesCreated(1, 1, 0, address(0), address(0), 0, 0, 0, 0, 0, 0, 0);
        vm.prank(stranger);
        uint256 sid = lsp.createSeries(1, 0, r1);
        assertEq(sid, 1);
        assertEq(lsp.seriesBySlot(1, 0), 1);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertEq(s.p0, 100 * P);
        assertEq(s.pMin, 70 * P);
        assertEq(s.pMax, 130 * P);
        assertEq(s.expiry, EXPIRY);
        assertEq(s.mintClose, EXPIRY - 2 hours);
        assertEq(s.mintFeeBps, 25);
        assertEq(s.settleFeeBps, 25);
        assertEq(s.bandBps, 3000);
        TrnchLspToken l = _long(sid);
        TrnchLspToken sh = _short(sid);
        assertEq(l.name(), "NVDA Long 2026-12-11");
        assertEq(l.symbol(), "NVDAL-261211");
        assertEq(sh.name(), "NVDA Short 2026-12-11");
        assertEq(sh.symbol(), "NVDAS-261211");
        assertEq(l.decimals(), 6);
        assertEq(l.core(), address(lsp));
        assertEq(l.series(), sid);
        assertTrue(l.isLong());
        assertFalse(sh.isLong());
    }

    function test_CreateSeries_TwapOfOpenWindow() public {
        agg.push(int256(110 * P), START + 900);
        agg.push(int256(500 * P), START + 30 minutes + 1); // apres la fenetre : ignore
        uint256 sid = _create();
        TrnchLsp.Series memory s = lsp.series(sid);
        assertEq(s.p0, 105 * P);
        assertEq(s.pMin, 7350 * P / 100);
        assertEq(s.pMax, 13650 * P / 100);
    }

    function test_CreateSeries_Windows() public {
        vm.warp(START + 30 minutes);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.createSeries(1, 0, r1);
        vm.warp(EXPIRY - 27 hours);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.createSeries(1, 0, r1);
        vm.warp(EXPIRY - 27 hours - 1);
        agg.push(int256(100 * P), EXPIRY - 27 hours - 2); // garde le flux vivant, hors fenetre d'ouverture
        lsp.createSeries(1, 0, r1);
    }

    function test_CreateSeries_Reverts() public {
        vm.warp(START + 30 minutes + 1);
        vm.expectRevert(TrnchLsp.UnknownMarket.selector);
        lsp.createSeries(2, 0, r1);
        vm.expectRevert(TrnchLsp.UnknownSlot.selector);
        lsp.createSeries(1, 1, r1);
        vm.prank(owner);
        lsp.setPaused(true);
        vm.expectRevert(TrnchLsp.IsPaused.selector);
        lsp.createSeries(1, 0, r1);
        vm.prank(owner);
        lsp.setPaused(false);
        lsp.createSeries(1, 0, r1);
        vm.expectRevert(abi.encodeWithSelector(TrnchLsp.SeriesExists.selector, 1));
        lsp.createSeries(1, 0, r1);
    }

    function test_CreateSeries_HintChecks() public {
        uint80 r2 = agg.push(int256(101 * P), START - 60);
        vm.warp(START + 30 minutes + 1);
        vm.expectRevert(TrnchLsp.HintTooEarly.selector);
        lsp.createSeries(1, 0, r1);
        uint80 r3 = agg.push(int256(102 * P), START + 60);
        vm.expectRevert(TrnchLsp.HintTooLate.selector);
        lsp.createSeries(1, 0, r3);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.createSeries(1, 0, r3 + 5);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.createSeries(1, 0, uint80(7 << 64) | 1);
        uint256 sid = lsp.createSeries(1, 0, r2);
        // (101 * 60 + 102 * 1740) / 1800
        assertEq(lsp.series(sid).p0, (101 * P * 60 + 102 * P * 1740) / 1800);
    }

    function test_CreateSeries_StaleAndInvalidPrice() public {
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(EXPIRY + 7 days));
        vm.warp(START + 7 days + 30 minutes + 1);
        vm.expectRevert(TrnchLsp.FeedStale.selector);
        lsp.createSeries(1, 1, r1);
        uint80 bad = agg.push(0, START + 7 days - 1);
        vm.expectRevert(TrnchLsp.InvalidPrice.selector);
        lsp.createSeries(1, 1, bad);
        uint80 neg = agg.push(-1, START + 7 days + 5);
        vm.expectRevert(TrnchLsp.HintTooLate.selector);
        lsp.createSeries(1, 1, neg);
        agg.push(int256(100 * P), START + 7 days + 1800);
        vm.expectRevert(TrnchLsp.InvalidPrice.selector);
        lsp.createSeries(1, 1, bad);
    }

    // ---------------------------------------------------------------------------------------------- mint

    function test_Mint_PaysFeeAndMintsPairs() public {
        uint256 sid = _create();
        (uint256 total, uint256 fee) = lsp.previewMint(sid, 1000e6);
        assertEq(fee, 2.5e6);
        assertEq(total, 1002.5e6);
        uint256 before = usdg.balanceOf(alice);
        vm.expectEmit(true, true, true, true, address(lsp));
        emit TrnchLsp.Minted(sid, alice, bob, 1000e6, 2.5e6);
        vm.prank(alice);
        lsp.mint(sid, 1000e6, bob);
        assertEq(before - usdg.balanceOf(alice), total);
        assertEq(_long(sid).balanceOf(bob), 1000e6);
        assertEq(_short(sid).balanceOf(bob), 1000e6);
        assertEq(lsp.series(sid).collateral, 1000e6);
        assertEq(lsp.accruedFees(), 2.5e6);
        assertEq(lsp.marketOf(1).openCollateral, 1000e6);
    }

    function test_Mint_FeeRoundsUp() public {
        uint256 sid = _create();
        (, uint256 fee) = lsp.previewMint(sid, 1e6 + 1);
        assertEq(fee, 2501);
        _mint(alice, sid, 1e6 + 1);
        assertEq(lsp.accruedFees(), 2501);
        (, fee) = lsp.previewMint(sid, 1_234_567);
        assertEq(fee, 3087); // 3086.4175 -> 3087
    }

    function test_Mint_Reverts() public {
        uint256 sid = _create();
        vm.startPrank(alice);
        vm.expectRevert(TrnchLsp.BelowMinimum.selector);
        lsp.mint(sid, 1e6 - 1, alice);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.mint(sid, 1e6, address(0));
        vm.expectRevert(TrnchLsp.UnknownSeries.selector);
        lsp.mint(2, 1e6, alice);
        vm.stopPrank();
        _mint(alice, sid, 1e6);
    }

    function test_Mint_DepositCap() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.setCaps(1, 150e6, 0);
        _mint(alice, sid, 100e6);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.DepositCapExceeded.selector);
        lsp.mint(sid, 50e6 + 1, bob);
        _mint(bob, sid, 50e6);
        // cap abaisse sous l'encours : mint bloque, sorties libres
        vm.prank(owner);
        lsp.setCaps(1, 0, 0);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.DepositCapExceeded.selector);
        lsp.mint(sid, 1e6, alice);
        vm.prank(alice);
        lsp.recombine(sid, 100e6, alice);
        assertEq(lsp.marketOf(1).openCollateral, 50e6);
        vm.prank(owner);
        lsp.setCaps(1, 100e6, 0);
        _mint(alice, sid, 50e6);
        TrnchLsp.Series memory s = _settleAt(sid, int256(100 * P));
        assertEq(s.collateral, 100e6);
        assertEq(lsp.marketOf(1).openCollateral, 0, "serie reglee hors encours");
    }

    /// Plafond par adresse : sur l'appelant seul ; personne ne peut remplir le plafond d'un autre ; recombiner ne le
    /// libere pas.
    function test_Mint_PerAddressCap() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.setCaps(1, 1_000_000e6, 100e6);
        _fund(stranger);
        _mint(alice, sid, 60e6);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.PerAddressCapExceeded.selector);
        lsp.mint(sid, 40e6 + 1, alice);
        // le payeur est limite meme s'il envoie a un autre receveur
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.PerAddressCapExceeded.selector);
        lsp.mint(sid, 40e6 + 1, bob);
        // un tiers ne consomme pas le plafond du receveur
        vm.prank(bob);
        lsp.mint(sid, 100e6, alice);
        assertEq(lsp.mintedBy(sid, alice), 60e6);
        assertEq(lsp.mintedBy(sid, bob), 100e6);
        _mint(alice, sid, 40e6);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.PerAddressCapExceeded.selector);
        lsp.mint(sid, 1e6, stranger);
        // recombiner ne remet pas le compteur a zero
        vm.prank(alice);
        lsp.recombine(sid, 200e6, alice);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.PerAddressCapExceeded.selector);
        lsp.mint(sid, 1e6, alice);
        // 0 = pas de plafond
        vm.prank(owner);
        lsp.setCaps(1, 1_000_000e6, 0);
        _mint(bob, sid, 500e6);
    }

    function test_Mint_ClosesAtMintClose() public {
        uint256 sid = _create();
        vm.warp(EXPIRY - 2 hours - 1);
        _mint(alice, sid, 1e6);
        vm.warp(EXPIRY - 2 hours);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.MintClosed.selector);
        lsp.mint(sid, 1e6, alice);
    }

    function test_Mint_TaxTokenRejected() public {
        MockTaxToken tax = new MockTaxToken();
        TrnchLsp l2 = new TrnchLsp(owner, address(0), address(tax), feeTo, new address[](0));
        vm.startPrank(owner);
        l2.addMarket("NVDA", address(agg), 1 days, 3000, 1e12, 0);
        l2.scheduleSlots(1, _u64(START), _u64(EXPIRY));
        vm.stopPrank();
        vm.warp(START + 30 minutes + 1);
        uint256 sid = l2.createSeries(1, 0, r1);
        tax.mint(alice, 100e6);
        vm.startPrank(alice);
        tax.approve(address(l2), type(uint256).max);
        vm.expectRevert(TrnchLsp.TransferShortfall.selector);
        l2.mint(sid, 10e6, alice);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------- recombine

    function test_Recombine_FreeAnytimeBeforeSettlement() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.prank(owner);
        lsp.setPaused(true);
        vm.warp(EXPIRY + 5 days); // apres echeance, non regle
        uint256 before = usdg.balanceOf(bob);
        vm.expectEmit(true, true, true, true, address(lsp));
        emit TrnchLsp.Recombined(sid, alice, bob, 40e6);
        vm.prank(alice);
        lsp.recombine(sid, 40e6, bob);
        assertEq(usdg.balanceOf(bob) - before, 40e6);
        assertEq(_long(sid).totalSupply(), 60e6);
        assertEq(_short(sid).totalSupply(), 60e6);
        assertEq(lsp.series(sid).collateral, 60e6);
    }

    function test_Recombine_Reverts() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.startPrank(alice);
        vm.expectRevert(TrnchLsp.ZeroAmount.selector);
        lsp.recombine(sid, 0, alice);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.recombine(sid, 1, address(0));
        _long(sid).transfer(bob, 1);
        vm.expectRevert();
        lsp.recombine(sid, 100e6, alice); // manque 1 Long
        vm.stopPrank();
        _settleAt(sid, int256(100 * P));
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.AlreadySettled.selector);
        lsp.recombine(sid, 1e6, alice);
    }

    // ---------------------------------------------------------------------------------------------- settle

    function test_Settle_QuietWindowUsesPriceInForce() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(115 * P), WS - 5 hours); // aucun round dans l'heure
        vm.warp(EXPIRY + 1);
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.Settled(sid, 115 * P, 750_000, false);
        vm.prank(stranger);
        lsp.settle(sid, h);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertTrue(s.settled);
        assertEq(s.settlePrice, 115 * P);
        assertEq(s.longPayout, 750_000);
        assertFalse(s.fallbackUsed);
    }

    function test_Settle_TwapAcrossRounds() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 100);
        agg.push(int256(110 * P), WS + 600);
        agg.push(int256(120 * P), WS + 2400);
        agg.push(int256(200 * P), EXPIRY); // a l'echeance : poids nul
        agg.push(int256(999 * P), EXPIRY + 1); // apres : ignore
        vm.warp(EXPIRY + 10);
        lsp.settle(sid, h);
        uint256 expected = (100 * P * 600 + 110 * P * 1800 + 120 * P * 1200) / 3600;
        assertEq(lsp.series(sid).settlePrice, expected);
        assertEq(lsp.series(sid).longPayout, (expected - 70 * P) * 1e6 / (60 * P));
    }

    function test_Settle_HintExactlyAtWindowStart() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(85 * P), WS);
        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).longPayout, 250_000);
    }

    function test_Settle_PhaseChangeInWindow() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 100);
        agg.push(int256(104 * P), WS + 900);
        agg.nextPhase();
        uint80 p2 = agg.push(int256(108 * P), WS + 1800);
        assertEq(p2, uint80(2 << 64) | 1);
        uint80 last = agg.push(int256(112 * P), WS + 2700);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, h);
        vm.expectRevert(TrnchLsp.HintTooLate.selector);
        lsp.settle(sid, last);
        // the fallback path applies after its delay, on the round in force at expiry
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settleFallback(sid, h);
        lsp.settleFallback(sid, last);
        assertEq(lsp.series(sid).settlePrice, 112 * P);
    }

    function test_Settle_HintInNewPhase() public {
        uint256 sid = _create();
        agg.push(int256(100 * P), WS - 100);
        agg.nextPhase();
        uint80 h = agg.push(int256(90 * P), WS - 50);
        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).settlePrice, 90 * P);
    }

    function test_Settle_NonCanonicalHint() public {
        uint256 sid = _create();
        uint80 early = agg.push(int256(100 * P), WS - 200);
        uint80 good = agg.push(int256(101 * P), WS - 100);
        uint80 late = agg.push(int256(102 * P), WS + 100);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.HintTooEarly.selector);
        lsp.settle(sid, early);
        vm.expectRevert(TrnchLsp.HintTooLate.selector);
        lsp.settle(sid, late);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settle(sid, late + 1);
        // seul le round en vigueur a WS est accepte
        lsp.settle(sid, good);
        assertEq(lsp.series(sid).settlePrice, (101 * P * 100 + 102 * P * 3500) / 3600);
    }

    function test_Settle_HintTooEarlyAcrossPhase() public {
        uint256 sid = _create();
        uint80 old = agg.push(int256(100 * P), WS - 200);
        agg.nextPhase();
        uint80 h = agg.push(int256(90 * P), WS - 100);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, old);
        lsp.settle(sid, h);
    }

    function test_Settle_Bounds() public {
        int256[6] memory prices =
            [int256(70 * P), int256(130 * P), int256(60 * P), int256(140 * P), int256(100 * P), int256(70 * P + 1)];
        uint256[6] memory expected = [uint256(0), 1e6, 0, 1e6, 500_000, 0];
        for (uint256 i; i < 6; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 sid = _create();
            assertEq(_settleAt(sid, prices[i]).longPayout, expected[i]);
            vm.revertToState(snap);
        }
    }

    function test_Settle_TooEarlyAndTwice() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 10);
        vm.warp(EXPIRY);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.settle(sid, h);
        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        vm.expectRevert(TrnchLsp.AlreadySettled.selector);
        lsp.settle(sid, h);
        vm.expectRevert(TrnchLsp.UnknownSeries.selector);
        lsp.settle(7, h);
    }

    function test_Settle_DeadFeedReverts() public {
        uint256 sid = _create();
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.FeedStale.selector);
        lsp.settle(sid, r1);
        agg.setDead(true);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settle(sid, r1);
    }

    function test_Settle_InvalidPriceInWindow() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 10);
        agg.push(0, WS + 10);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.InvalidPrice.selector);
        lsp.settle(sid, h);
    }

    function test_Settle_RoundLimit() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 1);
        for (uint256 i = 1; i <= 200; ++i) {
            agg.push(int256(100 * P + i), WS + i);
        }
        uint256 snap = vm.snapshotState();
        vm.warp(EXPIRY + 1);
        lsp.settle(sid, h);
        assertTrue(lsp.series(sid).settled);
        vm.revertToState(snap);
        agg.push(int256(100 * P), WS + 201);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.TooManyRounds.selector);
        lsp.settle(sid, h);
    }

    function test_Settle_StarvedReadReverts() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 10);
        agg.setGasBomb(h + 1); // le round suivant epuise le gaz
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.InsufficientGas.selector);
        lsp.settle{gas: 5_000_000}(sid, h);
        assertFalse(lsp.series(sid).settled);
    }

    function test_Settle_SameResultWhateverCaller() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(93 * P), WS - 30);
        agg.push(int256(97 * P), WS + 1000);
        vm.warp(EXPIRY + 1);
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        lsp.settle(sid, h);
        TrnchLsp.Series memory a = lsp.series(sid);
        vm.revertToState(snap);
        vm.warp(EXPIRY + 3 days);
        vm.prank(bob);
        lsp.settle(sid, h);
        TrnchLsp.Series memory b = lsp.series(sid);
        assertEq(a.settlePrice, b.settlePrice);
        assertEq(a.longPayout, b.longPayout);
    }

    // ---------------------------------------------------------------------------------------------- fallback

    function test_Fallback_StaleRoundSettlesAtItsPrice() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.warp(EXPIRY + 72 hours);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.settleFallback(sid, r1);
        vm.warp(EXPIRY + 72 hours + 1);
        // round en vigueur a l'echeance vieux de 4 jours mais positif : regle sur son prix (ici P0, donc 0,5)
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.Settled(sid, 100 * P, 500_000, true);
        vm.prank(stranger);
        lsp.settleFallback(sid, r1);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertTrue(s.fallbackUsed);
        assertEq(s.longPayout, 500_000);
        vm.expectRevert(TrnchLsp.AlreadySettled.selector);
        lsp.settleFallback(sid, r1);
    }

    function test_Fallback_FreshRoundAtExpiry() public {
        uint256 sid = _create();
        uint80 early = agg.push(int256(80 * P), EXPIRY - 20 hours);
        uint80 h = agg.push(int256(115 * P), EXPIRY - 7200);
        uint80 late = agg.push(int256(50 * P), EXPIRY + 5);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.HintTooEarly.selector);
        lsp.settleFallback(sid, early);
        vm.expectRevert(TrnchLsp.HintTooLate.selector);
        lsp.settleFallback(sid, late);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settleFallback(sid, late + 1);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settleFallback(sid, 0);
        lsp.settleFallback(sid, h);
        assertEq(lsp.series(sid).settlePrice, 115 * P);
        assertEq(lsp.series(sid).longPayout, 750_000);
    }

    function test_Fallback_DeadProxyWaitsForNeutral() public {
        uint256 sid = _create();
        _mint(alice, sid, 10e6);
        agg.setDead(true);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settleFallback(sid, r1);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settleFallback(sid, 0);
        vm.warp(EXPIRY + 14 days + 1);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
        vm.prank(alice);
        lsp.redeem(sid, 10e6, 10e6, alice);
    }

    function test_Fallback_InvalidAnswerWaitsForNeutral() public {
        uint256 sid = _create();
        uint80 h = agg.push(0, EXPIRY - 60);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.InvalidPrice.selector);
        lsp.settleFallback(sid, h);
        vm.warp(EXPIRY + 14 days + 1);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
    }

    function test_ScheduleSlots_ShortestSlotIsCreatable() public {
        uint64 s0 = EXPIRY + 3 days;
        uint64 e0 = s0 + 1 days + 270 minutes;
        assertEq(lsp.CREATE_CLOSE_BEFORE(), 27 hours);
        assertEq(lsp.MIN_SLOT_LENGTH(), 1 days + 270 minutes);
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(s0), _u64(e0));
        uint80 h = agg.push(int256(100 * P), s0 - 60);
        vm.warp(s0 + 30 minutes + 1);
        lsp.createSeries(1, 1, h);
        assertEq(lsp.seriesBySlot(1, 1), 1);
    }

    function test_Fallback_FreshnessFromWindowStart() public {
        uint256 sid = _create();
        // round en vigueur publie 1 jour + 30 min avant l'echeance : frais au debut de la fenetre (regle du settle)
        uint80 h = agg.push(int256(120 * P), EXPIRY - 1 days - 30 minutes);
        vm.warp(EXPIRY + 72 hours + 1);
        lsp.settleFallback(sid, h);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertEq(s.settlePrice, 120 * P);
        assertEq(s.longPayout, lsp.payoutAt(120 * P, s.pMin, s.pMax));
    }

    /// Fermeture de plusieurs jours : le dernier round positif <= echeance fait foi, meme tres vieux.
    function test_Fallback_StalePositiveRoundBeyondHeartbeat() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(120 * P), EXPIRY - 4 days);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.FeedStale.selector); // settle impossible : round plus vieux que le heartbeat
        lsp.settle(sid, h);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.TooEarly.selector); // fallback ouvert seulement apres 72 h
        lsp.settleFallback(sid, h);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.FeedStale.selector);
        lsp.settle(sid, h);
        lsp.settleFallback(sid, h);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertEq(s.settlePrice, 120 * P);
        assertEq(s.longPayout, lsp.payoutAt(120 * P, s.pMin, s.pMax));
        assertTrue(s.fallbackUsed);
    }

    function test_Neutral_TerminalPath() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        // fenetre impossible a parcourir : plus de MAX_ROUNDS rounds, et la fonction de repli n'est pas appelee
        uint80 h = agg.push(int256(100 * P), WS - 1);
        for (uint256 i = 1; i <= 201; ++i) {
            agg.push(int256(100 * P + i), WS + i);
        }
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.TooManyRounds.selector);
        lsp.settle(sid, h);
        vm.warp(EXPIRY + 14 days);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.settleNeutral(sid);
        vm.warp(EXPIRY + 14 days + 1);
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.Settled(sid, 0, 500_000, true);
        vm.prank(stranger);
        lsp.settleNeutral(sid);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertTrue(s.settled && s.fallbackUsed);
        assertEq(s.longPayout, 500_000);
        assertEq(lsp.marketOf(1).openCollateral, 0);
        vm.expectRevert(TrnchLsp.AlreadySettled.selector);
        lsp.settleNeutral(sid);
        vm.prank(alice);
        lsp.redeem(sid, 100e6, 100e6, alice);
        vm.expectRevert(TrnchLsp.UnknownSeries.selector);
        lsp.settleNeutral(9);
    }

    function test_Neutral_GasBurningFeed() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 10);
        agg.setGasBomb(h + 1);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.InsufficientGas.selector);
        lsp.settle{gas: 5_000_000}(sid, h);
        vm.expectRevert(TrnchLsp.InsufficientGas.selector);
        lsp.settleFallback{gas: 5_000_000}(sid, h);
        vm.warp(EXPIRY + 14 days + 1);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
    }

    // ---------------------------------------------------------------------------------------------- phases

    /// Deux phases actives en meme temps : la plus recente qui a publie a t ou avant gagne, l'autre hint est refuse.
    function test_Phase_NewestPhaseWinsAtWindowStart() public {
        uint256 sid = _create();
        uint80 old = agg.push(int256(100 * P), WS - 100);
        agg.push(int256(110 * P), WS + 600); // l'ancien agregateur publie encore
        agg.nextPhase();
        uint80 h = agg.pushTo(2, int256(90 * P), WS - 50);
        agg.pushTo(1, int256(110 * P), EXPIRY + 600);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, old);
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).settlePrice, 90 * P); // les rounds de la phase 1 sont ignores
    }

    /// La nouvelle phase demarre dans la fenetre : settle revert.
    function test_Phase_SwitchAtRoundOneInsideWindow() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 100);
        agg.push(int256(101 * P), WS + 1800); // ancienne phase, apres la bascule : ignore
        agg.nextPhase();
        agg.pushTo(2, int256(100 * P), WS + 600);
        agg.pushTo(2, int256(102 * P), WS + 2400);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, h);
    }

    function test_Phase_SkipsEmptyPhaseAndTies() public {
        uint256 sid = _create();
        uint80 h = agg.push(int256(100 * P), WS - 100);
        agg.nextPhase(); // phase 2 vide
        agg.nextPhase();
        agg.pushTo(3, int256(120 * P), WS + 1800);
        // meme horodatage dans l'ancienne phase : la phase recente gagne
        agg.pushTo(1, int256(80 * P), WS + 1800);
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector); // an empty phase in between does not hide the phase 3 start
        lsp.settle(sid, h);
    }

    function test_Phase_OldHintRefusedAcrossEmptyPhase() public {
        uint256 sid = _create();
        uint80 old = agg.push(int256(100 * P), WS - 200);
        agg.nextPhase(); // phase 2 vide
        agg.nextPhase();
        uint80 h = agg.pushTo(3, int256(95 * P), WS - 100);
        agg.pushTo(1, int256(100 * P), EXPIRY + 60); // l'ancien agregateur publie encore
        vm.warp(EXPIRY + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settle(sid, old);
        vm.expectRevert(TrnchLsp.RoundMissing.selector);
        lsp.settle(sid, uint80(2 << 64) | 1);
        lsp.settle(sid, h);
        assertEq(lsp.series(sid).settlePrice, 95 * P);
    }

    function test_Phase_FallbackUsesCanonicalRound() public {
        uint256 sid = _create();
        uint80 rOld = agg.push(int256(100 * P), EXPIRY - 10);
        agg.push(int256(100 * P), EXPIRY + 600);
        agg.nextPhase();
        uint80 rNew = agg.pushTo(2, int256(115 * P), EXPIRY - 20);
        vm.warp(EXPIRY + 72 hours + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.settleFallback(sid, rOld);
        lsp.settleFallback(sid, rNew);
        assertEq(lsp.series(sid).settlePrice, 115 * P);
    }

    function test_Phase_P0UsesSameRule() public {
        // phase 2 already active before the opening: only its round sets P0
        agg.nextPhase();
        uint80 h2 = agg.pushTo(2, int256(110 * P), START - 300);
        agg.pushTo(1, int256(90 * P), START + 600);
        vm.warp(START + 30 minutes + 1);
        vm.expectRevert(TrnchLsp.PhaseChange.selector);
        lsp.createSeries(1, 0, r1);
        uint256 sid = lsp.createSeries(1, 0, h2);
        assertEq(lsp.series(sid).p0, 110 * P);
    }

    // ---------------------------------------------------------------------------------------------- redeem

    function test_Redeem_PaysPayoutMinusFee() public {
        uint256 sid = _create();
        _mint(alice, sid, 1000e6);
        TrnchLspToken l = _long(sid);
        vm.prank(alice);
        l.transfer(bob, 400e6);
        _settleAt(sid, int256(85 * P)); // longPayout 0,25
        (uint256 g, uint256 f, uint256 n) = lsp.previewRedeem(sid, 400e6, 0);
        assertEq(g, 100e6);
        assertEq(f, 0.25e6);
        assertEq(n, 99.75e6);
        uint256 before = usdg.balanceOf(bob);
        vm.expectEmit(true, true, true, true, address(lsp));
        emit TrnchLsp.Redeemed(sid, bob, bob, 400e6, 0, 100e6, 0.25e6);
        vm.prank(bob);
        lsp.redeem(sid, 400e6, 0, bob);
        assertEq(usdg.balanceOf(bob) - before, 99.75e6);
        before = usdg.balanceOf(alice);
        vm.prank(alice);
        lsp.redeem(sid, 600e6, 1000e6, alice);
        // 600 x 0,25 + 1000 x 0,75 = 900 ; frais 2,25
        assertEq(usdg.balanceOf(alice) - before, 900e6 - 2.25e6);
        assertEq(lsp.series(sid).collateral, 0);
        assertEq(_long(sid).totalSupply(), 0);
        assertEq(usdg.balanceOf(address(lsp)), lsp.accruedFees());
    }

    function test_Redeem_FeeRoundsUpAndDust() public {
        uint256 sid = _create();
        _mint(alice, sid, 1e6);
        _settleAt(sid, int256(100 * P)); // 0,5
        (uint256 g, uint256 f, uint256 n) = lsp.previewRedeem(sid, 3, 0);
        assertEq(g, 1); // floor(1,5)
        assertEq(f, 1); // ceil(0,0025)
        assertEq(n, 0);
        vm.prank(alice);
        lsp.redeem(sid, 3, 0, alice);
        assertEq(lsp.series(sid).collateral, 1e6 - 1);
    }

    function test_Redeem_Reverts() public {
        uint256 sid = _create();
        _mint(alice, sid, 10e6);
        (uint256 g, uint256 f, uint256 n) = lsp.previewRedeem(sid, 1e6, 1e6);
        assertEq(g + f + n, 0);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.NotSettled.selector);
        lsp.redeem(sid, 1e6, 1e6, alice);
        _settleAt(sid, int256(100 * P));
        vm.startPrank(alice);
        vm.expectRevert(TrnchLsp.ZeroAmount.selector);
        lsp.redeem(sid, 0, 0, alice);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.redeem(sid, 1, 0, address(0));
        vm.expectRevert();
        lsp.redeem(sid, 10e6 + 1, 0, alice);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------- cancel

    /// Proposition, delai de 24 h, execution par n'importe qui ; le mint s'arrete.
    function test_Cancel_AfterDelayBeforeExpiry() public {
        uint256 sid = _create();
        _mint(alice, sid, 1000e6);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        lsp.proposeCancel(sid);
        vm.expectRevert(TrnchLsp.NoPendingCancel.selector);
        lsp.executeCancel(sid);
        uint64 t = uint64(block.timestamp);
        uint64 mc = EXPIRY - 2 hours;
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.CancelProposed(sid, t + 24 hours, mc);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(t + 24 hours - 1);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.executeCancel(sid);
        vm.warp(t + 24 hours);
        vm.prank(stranger);
        lsp.executeCancel(sid);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertTrue(s.cancelled);
        assertFalse(s.settled); // settles through `settle`, see test_Cancel_SettlesAtTwapOfProposalHour
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 1e6, alice);
        vm.expectRevert(TrnchLsp.NoPendingCancel.selector);
        lsp.executeCancel(sid);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.CancelAlreadyProposed.selector);
        lsp.proposeCancel(sid);
    }

    /// Prix de l'annulation : TWAP de l'heure [T, T + 1 h] qui suit la proposition, inconnu au moment de s'engager.
    function test_Cancel_SettlesAtTwapOfProposalHour() public {
        uint256 sid = _create();
        _mint(alice, sid, 1000e6);
        vm.warp(START + 2 days);
        uint64 t = uint64(block.timestamp);
        uint80 g = agg.push(int256(100 * P), t - 2 hours);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        // les rounds de l'heure suivante ne sont pas encore connus ; apres T + 1 h plus de revocation
        agg.push(int256(110 * P), t + 1800);
        agg.push(int256(120 * P), t + 2700);
        agg.push(int256(50 * P), t + 6 hours); // apres la fenetre : sans effet
        vm.warp(t + 24 hours);
        vm.prank(stranger);
        lsp.executeCancel(sid);
        vm.prank(stranger);
        lsp.settle(sid, g);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertTrue(s.settled && s.cancelled);
        assertFalse(s.fallbackUsed);
        uint256 twap = (100 * P * 1800 + 110 * P * 900 + 120 * P * 900) / 3600;
        assertEq(s.settlePrice, twap);
        assertEq(s.longPayout, lsp.payoutAt(twap, s.pMin, s.pMax));
        assertEq(s.longPayout, 625_000);
        assertEq(lsp.marketOf(1).openCollateral, 0);
        uint256 before = usdg.balanceOf(alice);
        vm.prank(alice);
        lsp.redeem(sid, 1000e6, 1000e6, alice);
        assertEq(usdg.balanceOf(alice) - before, 1000e6); // pas de frais de reglement
        vm.expectRevert(TrnchLsp.AlreadySettled.selector);
        lsp.settle(sid, g);
    }

    function test_Cancel_PriceClampedToBand() public {
        uint256 sid = _create();
        vm.warp(START + 2 days);
        uint64 t = uint64(block.timestamp);
        uint80 g = agg.push(int256(200 * P), t - 2 hours); // au-dessus de pMax (130)
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(t + 24 hours);
        lsp.executeCancel(sid);
        lsp.settle(sid, g);
        assertEq(lsp.series(sid).settlePrice, 200 * P);
        assertEq(lsp.series(sid).longPayout, 1e6);
    }

    /// Fenetre non calculable (flux perime) : settle revert, le repli regle sur le round en vigueur a T + 1 h, 72 h
    /// apres la fin de la fenetre ; pas de 0,5 / 0,5 ni de blocage de 14 jours.
    function test_Cancel_FeedStaleSettlesByFallback() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.warp(START + 3 days); // r1 (100) date de plus d'un jour : FeedStale
        uint64 t = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(t + 24 hours);
        lsp.executeCancel(sid);
        vm.expectRevert(TrnchLsp.FeedStale.selector);
        lsp.settle(sid, r1);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.settleFallback(sid, r1);
        vm.warp(t + 1 hours + 72 hours + 1);
        vm.prank(stranger);
        lsp.settleFallback(sid, r1);
        TrnchLsp.Series memory s = lsp.series(sid);
        assertTrue(s.settled && s.cancelled && s.fallbackUsed);
        assertEq(s.settlePrice, 100 * P);
        assertEq(s.longPayout, 500_000);
        vm.prank(alice);
        lsp.redeem(sid, 100e6, 100e6, alice);
        assertEq(usdg.balanceOf(address(lsp)), lsp.accruedFees());
    }

    /// Un round non positif a la fin de la fenetre : le repli revert, il reste le chemin neutre.
    function test_Cancel_NoPositiveRoundWaitsForNeutral() public {
        uint256 sid = _create();
        vm.warp(START + 3 days);
        uint64 t = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        uint80 bad = agg.push(0, t + 10);
        vm.warp(t + 24 hours);
        lsp.executeCancel(sid);
        vm.warp(t + 1 hours + 72 hours + 1);
        vm.expectRevert(TrnchLsp.InvalidPrice.selector);
        lsp.settleFallback(sid, bad);
        vm.warp(EXPIRY + 14 days + 1);
        lsp.settleNeutral(sid);
        assertEq(lsp.series(sid).longPayout, 500_000);
    }

    /// Une seule proposition par serie : ni apres une revocation, ni plus tard.
    function test_Cancel_OnlyOneProposalPerSeries() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.prank(owner);
        lsp.revokeCancel(sid);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.CancelAlreadyProposed.selector);
        lsp.proposeCancel(sid);
        vm.warp(block.timestamp + 5 days);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.CancelAlreadyProposed.selector);
        lsp.proposeCancel(sid);
    }

    /// Revue HEY du 14/12 : bande minimale 10 % aussi sur setBand.
    function test_SetBand_MinBand() public {
        vm.startPrank(owner);
        vm.expectRevert(TrnchLsp.BadBand.selector);
        lsp.setBand(1, 999);
        lsp.setBand(1, 1000);
        vm.stopPrank();
    }

    /// Revue HEY du 14/12 : la derniere proposition (mc - 25 h) s'execute des mc - 1 h.
    function test_Cancel_LastProposalWindowIsOneHour() public {
        uint256 sid = _create();
        uint64 mc = EXPIRY - 2 hours;
        vm.warp(mc - 25 hours);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(mc - 1 hours - 1);
        vm.expectRevert();
        lsp.executeCancel(sid);
        vm.warp(mc - 1 hours);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }

    /// proposeCancel passe si et seulement si la fenetre d'execution dure au moins 1 h.
    function testFuzz_ProposeCancel_WindowAtLeastOneHour(uint256 t) public {
        uint256 sid = _create();
        uint64 mc = EXPIRY - 2 hours;
        t = bound(t, block.timestamp, mc);
        vm.warp(t);
        vm.prank(owner);
        if (t + 25 hours <= mc) {
            lsp.proposeCancel(sid);
            (bool pending, uint64 eta, uint64 deadline) = lsp.cancelState(sid);
            assertTrue(pending);
            assertGe(uint256(deadline), uint256(eta) + 1 hours);
        } else {
            vm.expectRevert(TrnchLsp.TooLate.selector);
            lsp.proposeCancel(sid);
        }
    }

    function test_Cancel_NeverAfterMintClose() public {
        uint256 sid = _create();
        uint64 mc = EXPIRY - 2 hours;
        // proposition dont la fenetre d'execution durerait moins d'une heure : refusee (revue HEY du 14/12)
        vm.warp(mc - 25 hours + 1);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.proposeCancel(sid);
        // derniere proposition possible : executable de mc - 1 h a mintClose, plus apres
        vm.warp(mc - 25 hours);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        (bool pending, uint64 eta, uint64 deadline) = lsp.cancelState(sid);
        assertTrue(pending);
        assertEq(eta, mc - 1 hours);
        assertEq(deadline, mc);
        vm.warp(mc + 1);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.executeCancel(sid);
        (pending,,) = lsp.cancelState(sid);
        assertFalse(pending);
        vm.warp(mc);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }

    /// Pas de caducite a 72 h : une proposition non revoquee reste executable par n'importe qui jusqu'a mintClose.
    function test_Cancel_NoLapseBeforeMintClose() public {
        uint256 sid = _create();
        uint64 t = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(t + 72 hours + 1);
        (bool pending,,) = lsp.cancelState(sid);
        assertTrue(pending);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 1e6, bob);
        vm.prank(stranger);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }

    function test_Cancel_PendingSuspendsMintNotRecombine() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.prank(bob);
        vm.expectRevert(TrnchLsp.CancelPending.selector);
        lsp.mint(sid, 1e6, bob);
        // la sortie reste ouverte
        vm.prank(alice);
        lsp.recombine(sid, 40e6, alice);
        assertEq(lsp.series(sid).collateral, 60e6);
    }

    /// Revocation seulement pendant la premiere heure (avant que le prix de l'annulation soit connu).
    function test_Cancel_RevokeOnlyInFirstFiveMinutes() public {
        uint256 sid = _create();
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.NoPendingCancel.selector);
        lsp.revokeCancel(sid);
        uint64 t = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        lsp.revokeCancel(sid);
        vm.warp(t + 5 minutes);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.revokeCancel(sid);
        vm.warp(t + 5 minutes - 1);
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.CancelRevoked(sid);
        vm.prank(owner);
        lsp.revokeCancel(sid);
        (bool pending,,) = lsp.cancelState(sid);
        assertFalse(pending);
        _mint(bob, sid, 10e6);
        vm.warp(t + 25 hours);
        vm.expectRevert(TrnchLsp.NoPendingCancel.selector);
        lsp.executeCancel(sid);
    }

    /// Une fois la fenetre de prix ecoulee, l'annulation ne peut plus etre retiree : pas d'option pour le Safe.
    function test_Cancel_NoRevokeAfterPriceKnown() public {
        uint256 sid = _create();
        uint64 t = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        vm.warp(t + 2 hours);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.TooLate.selector);
        lsp.revokeCancel(sid);
    }

    // ---------------------------------------------------------------------------------------------- fees

    function test_Fees_TimelockAndSnapshot() public {
        uint256 sid = _create();
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.FeeTooHigh.selector);
        lsp.proposeFees(101, 25, feeTo);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.FeeTooHigh.selector);
        lsp.proposeFees(25, 101, feeTo);
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.ZeroAddress.selector);
        lsp.proposeFees(25, 25, address(0));
        vm.expectRevert(TrnchLsp.NoPendingFees.selector);
        lsp.applyFees();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        lsp.proposeFees(50, 100, bob);
        uint64 t = uint64(block.timestamp);
        vm.expectEmit(false, false, false, true, address(lsp));
        emit TrnchLsp.FeesProposed(50, 100, bob, t + 24 hours);
        vm.prank(owner);
        lsp.proposeFees(50, 100, bob);
        vm.warp(t + 24 hours - 1);
        vm.expectRevert(TrnchLsp.TooEarly.selector);
        lsp.applyFees();
        vm.warp(t + 24 hours);
        vm.prank(stranger);
        lsp.applyFees();
        assertEq(lsp.mintFeeBps(), 50);
        assertEq(lsp.settleFeeBps(), 100);
        assertEq(lsp.feeRecipient(), bob);
        // serie existante : frais d'origine
        assertEq(lsp.series(sid).mintFeeBps, 25);
        (, uint256 fee) = lsp.previewMint(sid, 1000e6);
        assertEq(fee, 2.5e6);
        // nouvelle serie : nouveaux frais
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(EXPIRY + 7 days));
        agg.push(int256(100 * P), START + 7 days - 60);
        vm.warp(START + 7 days + 30 minutes + 1);
        uint256 sid2 = lsp.createSeries(1, 1, uint80(1 << 64) | 2);
        assertEq(lsp.series(sid2).mintFeeBps, 50);
        assertEq(lsp.series(sid2).settleFeeBps, 100);
        assertEq(lsp.MAX_FEE_BPS(), 100);
    }

    function test_Fees_Revoke() public {
        vm.prank(owner);
        vm.expectRevert(TrnchLsp.NoPendingFees.selector);
        lsp.revokeFees();
        vm.prank(owner);
        lsp.proposeFees(100, 100, bob);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        lsp.revokeFees();
        vm.expectEmit(false, false, false, true, address(lsp));
        emit TrnchLsp.FeesRevoked();
        vm.prank(owner);
        lsp.revokeFees();
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(TrnchLsp.NoPendingFees.selector);
        lsp.applyFees();
        assertEq(lsp.mintFeeBps(), 25);
        assertEq(lsp.feeRecipient(), feeTo);
    }

    function test_SweepFees_ToRecipientByAnyone() public {
        uint256 sid = _create();
        vm.expectRevert(TrnchLsp.ZeroAmount.selector);
        lsp.sweepFees();
        _mint(alice, sid, 1000e6);
        vm.expectEmit(true, false, false, true, address(lsp));
        emit TrnchLsp.FeesSwept(feeTo, 2.5e6);
        vm.prank(stranger);
        lsp.sweepFees();
        assertEq(usdg.balanceOf(feeTo), 2.5e6);
        assertEq(lsp.accruedFees(), 0);
        assertEq(usdg.balanceOf(address(lsp)), 1000e6);
    }

    // ---------------------------------------------------------------------------------------------- pause, band

    function test_Pause_OnlyEntries() public {
        uint256 sid = _create();
        _mint(alice, sid, 100e6);
        vm.prank(stranger);
        vm.expectRevert(TrnchLsp.NotOwnerOrOperator.selector);
        lsp.setPaused(true);
        vm.expectEmit(false, false, false, true, address(lsp));
        emit TrnchLsp.Paused(true);
        vm.prank(owner);
        lsp.setPaused(true);
        vm.prank(alice);
        vm.expectRevert(TrnchLsp.IsPaused.selector);
        lsp.mint(sid, 1e6, alice);
        vm.startPrank(alice);
        lsp.recombine(sid, 10e6, alice);
        _long(sid).transfer(bob, 10e6);
        vm.stopPrank();
        _settleAt(sid, int256(130 * P));
        vm.prank(bob);
        lsp.redeem(sid, 10e6, 0, bob);
        vm.prank(alice);
        lsp.redeem(sid, 80e6, 90e6, alice);
        lsp.sweepFees();
    }

    function test_Band_OnlyFutureSeries() public {
        uint256 sid = _create();
        vm.prank(owner);
        lsp.setBand(1, 5000);
        assertEq(lsp.series(sid).pMin, 70 * P);
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(EXPIRY + 7 days));
        agg.push(int256(100 * P), START + 7 days - 60);
        vm.warp(START + 7 days + 30 minutes + 1);
        uint256 sid2 = lsp.createSeries(1, 1, uint80(1 << 64) | 2);
        assertEq(lsp.series(sid2).pMin, 50 * P);
        assertEq(lsp.series(sid2).pMax, 150 * P);
        assertEq(lsp.series(sid).pMax, 130 * P);
    }

    // ---------------------------------------------------------------------------------------------- token, payout

    function test_Token_OnlyCore() public {
        uint256 sid = _create();
        TrnchLspToken l = _long(sid);
        vm.prank(stranger);
        vm.expectRevert(TrnchLspToken.NotCore.selector);
        l.mint(stranger, 1);
        vm.prank(owner);
        vm.expectRevert(TrnchLspToken.NotCore.selector);
        l.burn(alice, 1);
    }

    function testFuzz_Payout_BoundedAndMonotonic(uint256 p0, uint16 band, uint256 a, uint256 b) public view {
        p0 = bound(p0, 1e6, 1e14);
        band = uint16(bound(band, 100, 9000));
        uint256 pMin = p0 * (10_000 - band) / 10_000;
        uint256 pMax = p0 * (10_000 + band) / 10_000;
        a = bound(a, 0, 3e14);
        b = bound(b, a, 3e14);
        uint256 la = lsp.payoutAt(a, pMin, pMax);
        uint256 lb = lsp.payoutAt(b, pMin, pMax);
        assertLe(la, 1e6);
        assertLe(lb, 1e6);
        assertLe(la, lb);
        if (a <= pMin) assertEq(la, 0);
        if (b >= pMax) assertEq(lb, 1e6);
    }

    function testFuzz_PairAlwaysWorthOne(uint256 amount, int256 price) public {
        amount = bound(amount, 1e6, 100_000e6);
        price = bound(price, 1, int256(300 * P));
        uint256 sid = _create();
        _mint(alice, sid, amount);
        TrnchLsp.Series memory s = _settleAt(sid, price);
        (uint256 g,,) = lsp.previewRedeem(sid, amount, amount);
        assertLe(g, amount);
        assertGe(g + 1, amount);
        assertLe(s.longPayout, 1e6);
        vm.prank(alice);
        lsp.redeem(sid, amount, amount, alice);
        assertGe(usdg.balanceOf(address(lsp)), lsp.accruedFees());
    }

    // ---------------------------------------------------------------------------------------------- fenetres et frais

    /// Une phase courante vide (updatedAt == 0) apres le round en vigueur : le fallback regle sur ce round.
    function test_Fallback_EmptyCurrentPhaseUsesRoundInForce() public {
        uint256 sid = _create();
        _mint(alice, sid, 1_000e6);
        uint80 h = agg.push(int256(140 * P), WS - 10);
        agg.nextPhase();
        vm.warp(EXPIRY + 72 hours + 1);
        lsp.settleFallback(sid, h);
        assertEq(lsp.series(sid).longPayout, 1e6);
    }

    /// Une proposition executable est appliquee par createSeries, quel que soit l'appelant.
    function test_Fees_CreateSeriesAppliesExecutableProposal() public {
        vm.prank(owner);
        lsp.proposeFees(0, 10, bob);
        vm.warp(START + 30 minutes + 1);
        vm.expectEmit(false, false, false, true, address(lsp));
        emit TrnchLsp.FeesApplied(0, 10, bob);
        vm.prank(stranger);
        uint256 sid = lsp.createSeries(1, 0, r1);
        assertEq(lsp.series(sid).mintFeeBps, 0);
        assertEq(lsp.series(sid).settleFeeBps, 10);
        assertEq(lsp.mintFeeBps(), 0);
        assertEq(lsp.feeRecipient(), bob);
        (,,, uint64 eta) = lsp.pendingFees();
        assertEq(eta, 0);
        vm.expectRevert(TrnchLsp.NoPendingFees.selector);
        lsp.applyFees();
    }

    /// Avant son delai, la proposition ne touche pas la serie creee.
    function test_Fees_CreateSeriesBeforeEtaKeepsCurrentFees() public {
        vm.warp(START + 30 minutes + 1 - 12 hours);
        vm.prank(owner);
        lsp.proposeFees(0, 0, bob);
        uint256 sid = _create();
        assertEq(lsp.series(sid).mintFeeBps, 25);
        assertEq(lsp.series(sid).settleFeeBps, 25);
        (,,, uint64 eta) = lsp.pendingFees();
        assertEq(eta, START + 30 minutes + 1 + 12 hours);
    }

    /// Une proposition expire 7 jours apres son delai : applyFees refuse, createSeries l'ignore.
    function test_Fees_ProposalLapsesSevenDaysAfterEta() public {
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(START + 7 days), _u64(EXPIRY + 7 days));
        uint64 t = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeFees(50, 50, bob);
        assertEq(lsp.FEE_PROPOSAL_WINDOW(), 7 days);
        uint256 snap = vm.snapshotState();
        vm.warp(t + 24 hours + 7 days);
        lsp.applyFees();
        assertEq(lsp.mintFeeBps(), 50);
        vm.revertToState(snap);
        vm.warp(t + 24 hours + 7 days + 1);
        vm.expectRevert(TrnchLsp.FeesExpired.selector);
        lsp.applyFees();
        agg.push(int256(100 * P), START + 7 days - 60);
        vm.warp(START + 7 days + 30 minutes + 1);
        uint256 sid = lsp.createSeries(1, 1, uint80(1 << 64) | 2);
        assertEq(lsp.series(sid).mintFeeBps, 25);
        assertEq(lsp.mintFeeBps(), 25);
        assertEq(lsp.feeRecipient(), feeTo);
        vm.prank(owner);
        lsp.revokeFees();
    }

    /// Le creneau le plus court, cree a la derniere seconde : l'annulation reste possible.
    function test_Cancel_ShortestSlotCreatedLastSecond() public {
        uint64 s0 = EXPIRY + 3 days;
        uint64 e0 = s0 + lsp.MIN_SLOT_LENGTH();
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(s0), _u64(e0));
        uint80 h = agg.push(int256(100 * P), s0 - 60);
        vm.warp(e0 - lsp.CREATE_CLOSE_BEFORE() - 1);
        uint256 sid = lsp.createSeries(1, 1, h);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        (, uint64 executableAt, uint64 deadline) = lsp.cancelState(sid);
        assertEq(deadline, lsp.series(sid).mintClose);
        assertGe(deadline - executableAt, 1 hours);
        vm.warp(deadline);
        vm.prank(owner);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }

    /// Toute serie creee, quel que soit son creneau et l'instant de creation, peut etre annulee.
    function testFuzz_Cancel_ReachableForEveryCreatedSeries(uint256 len, uint256 at, uint256 delay) public {
        uint64 s0 = EXPIRY + 3 days;
        uint64 e0 = s0 + uint64(bound(len, lsp.MIN_SLOT_LENGTH(), 10 days));
        vm.prank(owner);
        lsp.scheduleSlots(1, _u64(s0), _u64(e0));
        uint80 h = agg.push(int256(100 * P), s0 - 60);
        vm.warp(bound(at, s0 + 30 minutes + 1, e0 - lsp.CREATE_CLOSE_BEFORE() - 1));
        uint256 sid = lsp.createSeries(1, 1, h);
        uint64 p = uint64(block.timestamp);
        vm.prank(owner);
        lsp.proposeCancel(sid);
        (, uint64 executableAt, uint64 deadline) = lsp.cancelState(sid);
        assertEq(executableAt, p + 24 hours);
        assertGe(deadline, executableAt + 1 hours);
        assertLe(deadline, lsp.series(sid).mintClose);
        vm.warp(bound(delay, executableAt, deadline));
        vm.prank(owner);
        lsp.executeCancel(sid);
        assertTrue(lsp.series(sid).cancelled);
    }
}
