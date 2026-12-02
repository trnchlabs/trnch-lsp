// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title TrnchLspToken
 * @notice One side (Long or Short) of a `TrnchLsp` series. A plain ERC-20 with 6 decimals, like the USDG collateral:
 * one Long plus one Short of the same series are always worth exactly 1 USDG together. Only the core contract that
 * deployed it can mint and burn; transfers are never restricted. Name and symbol are set at creation, for example
 * "NVDA Long 2026-12-11" / "NVDAL-261211" and "NVDA Short 2026-12-11" / "NVDAS-261211".
 * @dev Deployed by `TrnchLsp.createSeries` with a plain CREATE: no proxy, no delegatecall, no upgrade.
 */
contract TrnchLspToken is ERC20 {
    /// @notice The `TrnchLsp` contract that deployed this token, the only address allowed to mint and burn.
    address public immutable core;
    /// @notice The series id of this token in `core`.
    uint256 public immutable series;
    /// @notice True for the Long side, false for the Short side.
    bool public immutable isLong;

    error NotCore();

    constructor(string memory name_, string memory symbol_, uint256 seriesId, bool long_) ERC20(name_, symbol_) {
        core = msg.sender;
        series = seriesId;
        isLong = long_;
    }

    modifier onlyCore() {
        if (msg.sender != core) revert NotCore();
        _;
    }

    /// @notice Same as USDG: 6 decimals.
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @notice Mints `amount` to `to`. Core only.
    function mint(address to, uint256 amount) external onlyCore {
        _mint(to, amount);
    }

    /// @notice Burns `amount` from `from`. Core only: the core burns the tokens of the caller of `recombine`/`redeem`.
    function burn(address from, uint256 amount) external onlyCore {
        _burn(from, amount);
    }
}
