// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Hop, VenueSwapper} from "./VenueSwapper.sol";
import {IPoolManager} from "./interfaces/IExternal.sol";

/// @notice Quotes hops by running them and reverting before payment. Meant for eth_call; it holds no funds.
contract RouteQuoter is VenueSwapper {
    error Quoted(uint256 amountOut);

    constructor(IPoolManager poolManager_, address weth_) VenueSwapper(poolManager_, weth_) {}

    /// @return amountOut Output after pool fees, or 0 when the pool cannot fill the whole amount.
    function quote(Hop[] calldata hops, uint256 amountIn) external returns (uint256 amountOut) {
        amountOut = amountIn;
        for (uint256 i; i < hops.length && amountOut != 0; ++i) {
            try this.run(hops[i], amountOut) {
                return 0;
            } catch (bytes memory reason) {
                amountOut = _decode(reason);
            }
        }
    }

    /// @notice Each path gets an equal share of the gas that is left, so one that crosses thousands of ticks reads as
    ///         unfillable and leaves enough for the rest.
    function quoteMany(Hop[][] calldata paths, uint256[] calldata amounts)
        external
        returns (uint256[] memory out)
    {
        out = new uint256[](paths.length);
        for (uint256 i; i < paths.length; ++i) {
            try this.quote{gas: gasleft() / (paths.length - i)}(paths[i], amounts[i]) returns (
                uint256 amountOut
            ) {
                out[i] = amountOut;
            } catch {}
        }
    }

    function run(Hop calldata hop, uint256 amountIn) external {
        if (msg.sender != address(this)) revert UnexpectedCallback();
        _swapHop(hop, amountIn, address(this));
    }

    function _settling(uint256 amountOut) internal pure override {
        revert Quoted(amountOut);
    }

    function _decode(bytes memory reason) private pure returns (uint256 amountOut) {
        if (reason.length != 36 || bytes4(reason) != Quoted.selector) return 0;
        assembly ("memory-safe") {
            amountOut := mload(add(reason, 36))
        }
    }
}
