// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {UniverseRegistry} from "./UniverseRegistry.sol";
import {Hop, VenueSwapper} from "./VenueSwapper.sol";
import {IPoolManager} from "./interfaces/IExternal.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @param amountIn Ignored for the last split, which takes what is left.
struct Split {
    uint256 amountIn;
    Hop[] hops;
}

/// @notice Swaps an exact input across approved pools. Holds nothing between transactions.
contract SwapRouter is VenueSwapper, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_SPLITS = 4;
    uint256 public constant MAX_HOPS = 2;

    UniverseRegistry public immutable registry;
    address public immutable feeRouter;

    event Swept(address indexed token, uint256 amount);

    error BadRoute();
    error PoolNotAllowed(uint8 venue, bytes32 id);
    error Unfilled(uint256 left);

    constructor(UniverseRegistry registry_, IPoolManager poolManager_, address weth_, address feeRouter_)
        VenueSwapper(poolManager_, weth_)
    {
        registry = registry_;
        feeRouter = feeRouter_;
    }

    /// @notice Swaps `amountIn` already transferred to this contract and sends the output to `to`.
    /// @return feePips Input-weighted pool fee along the route, in hundredths of a basis point.
    function swap(address tokenIn, address tokenOut, uint256 amountIn, address to, bytes calldata route)
        external
        nonReentrant
        returns (uint256 feePips)
    {
        Split[] memory splits = abi.decode(route, (Split[]));
        if (splits.length == 0 || splits.length > MAX_SPLITS) revert BadRoute();

        // Measured as differences, so tokens sent here by mistake never block a swap.
        uint256 idle = IERC20(tokenIn).balanceOf(address(this)) - amountIn;
        uint256 left = amountIn;
        for (uint256 i; i < splits.length; ++i) {
            uint256 part = i == splits.length - 1 ? left : splits[i].amountIn;
            if (part == 0 || part > left) revert BadRoute();
            left -= part;
            feePips += part * _path(tokenIn, tokenOut, part, to, splits[i].hops);
        }
        feePips /= amountIn;

        uint256 held = IERC20(tokenIn).balanceOf(address(this));
        if (held != idle) revert Unfilled(held - idle);
    }

    /// @notice Sends tokens left here by mistake to the fee router. Anyone may call it.
    function sweep(address token) external nonReentrant {
        uint256 amount = IERC20(token).balanceOf(address(this));
        if (amount == 0) return;
        IERC20(token).safeTransfer(feeRouter, amount);
        emit Swept(token, amount);
    }

    function _path(address tokenIn, address tokenOut, uint256 amount, address to, Hop[] memory hops)
        private
        returns (uint256 feePips)
    {
        uint256 n = hops.length;
        uint256 idle;
        if (n == 0 || n > MAX_HOPS || hops[0].tokenIn != tokenIn || hops[n - 1].tokenOut != tokenOut) {
            revert BadRoute();
        }
        for (uint256 i; i < n; ++i) {
            Hop memory hop = hops[i];
            if (i != 0 && hop.tokenIn != hops[i - 1].tokenOut) revert BadRoute();
            bytes32 id = hopId(hop);
            if (!registry.poolAllowed(keccak256(abi.encode(hop.venue, id)))) {
                revert PoolNotAllowed(hop.venue, id);
            }

            if (i == n - 1) {
                feePips += _swapHop(hop, amount, to);
                // A pool that runs dry takes less than it was given, and the rest would be stuck here.
                if (i != 0) {
                    uint256 held = IERC20(hop.tokenIn).balanceOf(address(this));
                    if (held != idle) revert Unfilled(held - idle);
                }
            } else {
                idle = IERC20(hop.tokenOut).balanceOf(address(this));
                feePips += _swapHop(hop, amount, address(this));
                amount = IERC20(hop.tokenOut).balanceOf(address(this)) - idle;
            }
        }
    }
}
