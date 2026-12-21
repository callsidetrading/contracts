// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IMetricPool, IPoolManager, IV3Pool, IWETH, PoolKey, V4SwapParams} from "./interfaces/IExternal.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

uint8 constant VENUE_UNISWAP_V3 = 1;
uint8 constant VENUE_UNISWAP_V4 = 2;
uint8 constant VENUE_SLIPSTREAM = 3;
uint8 constant VENUE_RAMSES = 4;
uint8 constant VENUE_METRIC = 5;

/// @param pool Ignored on Uniswap v4, where `extra` is the encoded PoolKey.
/// @param extra On Metric, passed on to the pool.
struct Hop {
    uint8 venue;
    address pool;
    address tokenIn;
    address tokenOut;
    bytes extra;
}

/// @notice Executes one exact-input hop on each supported venue, paying pools from this contract's own balance.
/// @dev Uniswap v3, Aerodrome Slipstream and Ramses share one pool interface and one callback.
abstract contract VenueSwapper {
    using SafeERC20 for IERC20;

    uint160 private constant MIN_SQRT_RATIO = 4_295_128_739;
    uint160 private constant MAX_SQRT_RATIO =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342;
    uint256 private constant V4_POOLS_SLOT = 6;
    uint24 private constant DYNAMIC_FEE = 0x800000;

    IPoolManager public immutable poolManager;
    address public immutable weth;

    address private transient _pool;
    address private transient _payToken;
    uint256 private transient _amountIn;

    error UnknownVenue(uint8 venue);
    error UnexpectedCallback();
    error PoolMismatch();

    constructor(IPoolManager poolManager_, address weth_) {
        poolManager = poolManager_;
        weth = weth_;
    }

    receive() external payable {
        if (msg.sender != weth && msg.sender != address(poolManager)) revert UnexpectedCallback();
    }

    /// @return id Registry id of the pool this hop uses.
    function hopId(Hop memory hop) public pure returns (bytes32 id) {
        if (hop.venue != VENUE_UNISWAP_V4) return bytes32(uint256(uint160(hop.pool)));
        return keccak256(abi.encode(abi.decode(hop.extra, (PoolKey))));
    }

    /// @return feePips The pool's own fee for this hop, in hundredths of a basis point. Zero on Metric, which
    ///         doesn't report one.
    function _swapHop(Hop memory hop, uint256 amountIn, address to) internal returns (uint256 feePips) {
        if (hop.venue == VENUE_UNISWAP_V4) return _swapV4(hop, amountIn, to);

        _pool = hop.pool;
        _payToken = hop.tokenIn;
        _amountIn = amountIn;
        bool zeroForOne = hop.tokenIn < hop.tokenOut;

        if (hop.venue == VENUE_METRIC) {
            (, address token0,) = IMetricPool(hop.pool).getImmutables();
            zeroForOne = hop.tokenIn == token0;
            IMetricPool(hop.pool)
                .swap(to, zeroForOne, _toInt128(amountIn), zeroForOne ? 0 : type(uint128).max, "", hop.extra);
        } else if (
            hop.venue == VENUE_UNISWAP_V3 || hop.venue == VENUE_SLIPSTREAM || hop.venue == VENUE_RAMSES
        ) {
            feePips = IV3Pool(hop.pool).fee();
            IV3Pool(hop.pool)
                .swap(
                    to, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, ""
                );
        } else {
            revert UnknownVenue(hop.venue);
        }
        _pool = address(0);
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        _pay(amount0, amount1);
    }

    function metricOmmSwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        _pay(amount0, amount1);
    }

    function _pay(int256 amount0, int256 amount1) private {
        if (msg.sender != _pool) revert UnexpectedCallback();
        uint256 paid = uint256(amount0 > 0 ? amount0 : amount1);
        _settling(paid == _amountIn ? _negated(amount0, amount1) : 0);
        IERC20(_payToken).safeTransfer(msg.sender, paid);
    }

    function _negated(int256 amount0, int256 amount1) private pure returns (uint256) {
        int256 out = amount0 < 0 ? amount0 : amount1;
        return out < 0 ? uint256(-out) : 0;
    }

    /// @dev Runs before payment. `amountOut` is 0 when the pool could not take the whole input. The quoter reverts
    ///         here.
    function _settling(uint256 amountOut) internal virtual {}

    function _swapV4(Hop memory hop, uint256 amountIn, address to) private returns (uint256) {
        _pool = address(poolManager);
        bytes memory out = poolManager.unlock(abi.encode(hop, amountIn, to));
        _pool = address(0);
        return abi.decode(out, (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || _pool != msg.sender) revert UnexpectedCallback();
        (Hop memory hop, uint256 amountIn, address to) = abi.decode(data, (Hop, uint256, address));
        PoolKey memory key = abi.decode(hop.extra, (PoolKey));

        bool zeroForOne = _currency(key.currency0) == hop.tokenIn;
        (address input, address output) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        if (_currency(input) != hop.tokenIn || _currency(output) != hop.tokenOut) revert PoolMismatch();

        int256 delta = poolManager.swap(
            key,
            V4SwapParams(zeroForOne, -int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1),
            ""
        );
        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);
        uint256 owed = uint256(uint128(-(zeroForOne ? d0 : d1)));
        uint256 got = uint256(uint128(zeroForOne ? d1 : d0));
        _settling(owed == amountIn ? got : 0);

        if (input == address(0)) {
            IWETH(weth).withdraw(owed);
            poolManager.settle{value: owed}();
        } else {
            poolManager.sync(input);
            IERC20(input).safeTransfer(address(poolManager), owed);
            poolManager.settle();
        }
        if (output == address(0)) {
            poolManager.take(output, address(this), got);
            IWETH(weth).deposit{value: got}();
            if (to != address(this)) IERC20(weth).safeTransfer(to, got);
        } else {
            poolManager.take(output, to, got);
        }
        return abi.encode(_v4Fee(key));
    }

    /// @dev v4 pools may hold native ETH, which Callside always handles as WETH.
    function _currency(address c) private view returns (address) {
        return c == address(0) ? weth : c;
    }

    function _v4Fee(PoolKey memory key) private view returns (uint256) {
        if (key.fee != DYNAMIC_FEE) return key.fee;
        bytes32 slot0 = poolManager.extsload(keccak256(abi.encode(keccak256(abi.encode(key)), V4_POOLS_SLOT)));
        return uint24(uint256(slot0) >> 208);
    }

    function _toInt128(uint256 x) private pure returns (int128) {
        if (x > uint128(type(int128).max)) revert PoolMismatch();
        return int128(uint128(x));
    }
}
