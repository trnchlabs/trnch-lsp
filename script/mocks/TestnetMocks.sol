// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @dev TESTNET ONLY. USDG stand-in: 6 decimals, anyone can mint. Never deploy on mainnet.
contract MockUSDG is ERC20 {
    constructor() ERC20("Mock USDG", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/**
 * @dev TESTNET ONLY. Minimal Chainlink AggregatorV3 stand-in for one market: a single phase (roundId = 1 << 64 | n),
 * 8 decimals, one round per `setPrice` call, stamped with the block time. Only the owner (the Safe) sets prices.
 */
contract MockFeed is Ownable {
    struct Round {
        int256 answer;
        uint256 updatedAt;
    }

    string public description;
    Round[] private _rounds;

    constructor(string memory description_, address owner_, int256 initialPrice) Ownable(owner_) {
        description = description_;
        _push(initialPrice);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function setPrice(int256 answer) external onlyOwner {
        _push(answer);
    }

    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80) {
        require(uint16(id >> 64) == 1, "no phase");
        uint64 n = uint64(id);
        if (n == 0 || n > _rounds.length) return (id, 0, 0, 0, 0);
        Round memory r = _rounds[n - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        uint80 id = uint80((uint256(1) << 64) | _rounds.length);
        Round memory r = _rounds[_rounds.length - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }

    function _push(int256 answer) private {
        require(answer > 0, "bad price");
        _rounds.push(Round(answer, block.timestamp));
    }
}
