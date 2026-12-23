// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {PoolKey, V4SwapParams} from "../../src/interfaces/IExternal.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Issuer-wide switches, as in the issuer's access-control registry.
contract MockIssuer {
    bool public paused;
    mapping(address => bool) public isBlocked;

    function setPaused(bool on) external {
        paused = on;
    }

    function setBlocked(address who, bool on) external {
        isBlocked[who] = on;
    }
}

/// @notice Behaves like the issuer's stock token behind its beacon: pause, blocklist, oracle pause, and an
///         ERC-8056 multiplier that changes displayed amounts and leaves raw balances alone.
contract MockStockToken is ERC20, ERC20Permit {
    MockIssuer public immutable ACCESS_CONTROLLED_REGISTRY;

    string private _name;
    string private _symbol;
    bool private _initialized;
    bool public tokenPaused;
    bool public oraclePaused;
    uint256 private _multiplier;
    uint256 private _newMultiplier;
    uint256 public effectiveAt;

    event Paused();
    event Unpaused();
    event OraclePaused();
    event OracleUnpaused();
    event UIMultiplierUpdated(uint256 oldMultiplier, uint256 newMultiplier, uint256 effectiveAtTimestamp);

    error IsPaused();
    error Blocked(address account);

    constructor(MockIssuer issuer_) ERC20("", "") ERC20Permit("Stock") {
        ACCESS_CONTROLLED_REGISTRY = issuer_;
        _initialized = true;
    }

    function initialize(string calldata name_, string calldata symbol_) external {
        require(!_initialized);
        _initialized = true;
        _name = name_;
        _symbol = symbol_;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function paused() public view returns (bool) {
        return tokenPaused || ACCESS_CONTROLLED_REGISTRY.paused();
    }

    function pause() external {
        tokenPaused = true;
        emit Paused();
    }

    function unpause() external {
        tokenPaused = false;
        emit Unpaused();
    }

    function pauseOracle() external {
        oraclePaused = true;
        emit OraclePaused();
    }

    function unpauseOracle() external {
        oraclePaused = false;
        emit OracleUnpaused();
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function uiMultiplier() public view returns (uint256) {
        if (block.timestamp >= effectiveAt && _newMultiplier != 0) return _newMultiplier;
        return _multiplier == 0 ? 1e18 : _multiplier;
    }

    function newUIMultiplier() external view returns (uint256) {
        return _newMultiplier == 0 ? 1e18 : _newMultiplier;
    }

    function updateMultiplier(uint256 next, uint256 at) external {
        require(next > 0 && at >= block.timestamp);
        _multiplier = uiMultiplier();
        _newMultiplier = next;
        effectiveAt = at;
        emit UIMultiplierUpdated(_multiplier, next, at);
    }

    function balanceOfUI(address who) external view returns (uint256) {
        return Math.mulDiv(balanceOf(who), uiMultiplier(), 1e18);
    }

    function _approve(address owner, address spender, uint256 value, bool emitEvent) internal override {
        _check(owner, spender);
        super._approve(owner, spender, value, emitEvent);
    }

    function _update(address from, address to, uint256 value) internal override {
        _check(from, to);
        if (ACCESS_CONTROLLED_REGISTRY.isBlocked(msg.sender)) revert Blocked(msg.sender);
        super._update(from, to, value);
    }

    function _check(address a, address b) private view {
        if (paused()) revert IsPaused();
        if (ACCESS_CONTROLLED_REGISTRY.isBlocked(a)) revert Blocked(a);
        if (ACCESS_CONTROLLED_REGISTRY.isBlocked(b)) revert Blocked(b);
    }
}

contract MockCash is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockWETH is ERC20("Wrapped Ether", "WETH") {
    /// @dev Fills pools without the ETH behind it, so only as much as was deposited can ever be withdrawn.
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok);
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

contract MockFeed {
    uint8 public constant decimals = 8;
    uint80 public round;
    int256 public answer;
    uint256 public updatedAt;

    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);

    function set(int256 answer_, uint256 at) external {
        answer = answer_;
        updatedAt = at;
        emit AnswerUpdated(answer_, ++round, at);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (round, answer, updatedAt, updatedAt, round);
    }
}

interface IV3Callback {
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external;
}

/// @notice A pool with a fixed price that runs out of liquidity the way a Uniswap v3 pool does: it takes part of the
///         input, asks to be paid for that, and the swap succeeds.
contract ShallowV3Pool {
    uint24 public constant fee = 500;
    IERC20 immutable tokenOut;
    uint256 immutable outPerIn;
    uint256 immutable maxIn;

    constructor(address tokenOut_, uint256 outPerIn_, uint256 maxIn_) {
        (tokenOut, outPerIn, maxIn) = (IERC20(tokenOut_), outPerIn_, maxIn_);
    }

    function swap(address to, bool zeroForOne, int256 amountIn, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        uint256 used = uint256(amountIn) < maxIn ? uint256(amountIn) : maxIn;
        uint256 out = used * outPerIn / 1e18;
        (amount0, amount1) = zeroForOne ? (int256(used), -int256(out)) : (-int256(out), int256(used));
        tokenOut.transfer(to, out);
        IV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
    }
}

/// @notice A concentrated-liquidity pool with one full-width position, so price impact follows v3 maths.
contract MockV3Pool {
    using SafeERC20 for IERC20;

    uint256 private constant Q96 = 1 << 96;

    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    uint160 public sqrtPriceX96;
    uint128 public liquidity;

    event Swap(
        address indexed sender,
        address indexed recipient,
        int256 amount0,
        int256 amount1,
        uint160 sqrtPriceX96,
        uint128 liquidity,
        int24 tick
    );

    constructor(address a, address b, uint24 fee_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        fee = fee_;
    }

    function set(uint160 sqrtPriceX96_, uint128 liquidity_) external {
        sqrtPriceX96 = sqrtPriceX96_;
        liquidity = liquidity_;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, 0, 0, 1, 1, 0, true);
    }

    function swap(address to, bool zeroForOne, int256 amountIn, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        uint256 net = uint256(amountIn) * (1e6 - fee) / 1e6;
        uint256 p = sqrtPriceX96;
        uint256 l = liquidity;
        uint256 next;
        uint256 out;
        if (zeroForOne) {
            next = Math.mulDiv(l * Q96, p, l * Q96 + net * p);
            out = Math.mulDiv(l, p - next, Q96);
            (amount0, amount1) = (amountIn, -int256(out));
        } else {
            next = p + Math.mulDiv(net, Q96, l);
            out = Math.mulDiv(l * Q96, next - p, next) / p;
            (amount0, amount1) = (-int256(out), amountIn);
        }
        sqrtPriceX96 = uint160(next);
        IERC20(zeroForOne ? token1 : token0).safeTransfer(to, out);

        IERC20 tokenIn = IERC20(zeroForOne ? token0 : token1);
        uint256 before = tokenIn.balanceOf(address(this));
        IV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(tokenIn.balanceOf(address(this)) >= before + uint256(amountIn), "IIA");
        emit Swap(msg.sender, to, amount0, amount1, uint160(next), uint128(l), 0);
    }
}

interface IV4Callback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/// @notice Uniswap v4's pool manager with a fixed price per pool. As in v4, a swap only runs up debts, and `unlock`
///         fails unless all of them are settled.
contract MockPoolManager {
    using SafeERC20 for IERC20;

    uint256[6] private _gap; // v4 keeps its pools in slot 6, and dynamic fees are read from there
    mapping(bytes32 id => uint256) private _slot0;
    mapping(bytes32 id => uint256[2]) private _price;
    mapping(address currency => int256) private _delta;
    uint256 private _unsettled;
    address private _synced;
    uint256 private _reserves;

    /// @param amount0 What `amount1` of the other currency is worth.
    function set(PoolKey calldata key, uint256 amount0, uint256 amount1, uint24 lpFee) external {
        bytes32 id = keccak256(abi.encode(key));
        _price[id] = [amount0, amount1];
        _slot0[id] = uint256(lpFee) << 208;
    }

    function unlock(bytes calldata data) external returns (bytes memory out) {
        out = IV4Callback(msg.sender).unlockCallback(data);
        require(_unsettled == 0, "CurrencyNotSettled");
    }

    function swap(PoolKey calldata key, V4SwapParams calldata p, bytes calldata) external returns (int256) {
        bytes32 id = keccak256(abi.encode(key));
        uint256 net = uint256(-p.amountSpecified) * (1e6 - (_slot0[id] >> 208)) / 1e6;
        (uint256 a, uint256 b) = (_price[id][0], _price[id][1]);
        int256 out = int256(p.zeroForOne ? net * b / a : net * a / b);
        (int256 d0, int256 d1) = p.zeroForOne ? (p.amountSpecified, out) : (out, p.amountSpecified);
        _account(key.currency0, d0);
        _account(key.currency1, d1);
        return d0 << 128 | int256(uint256(uint128(int128(d1))));
    }

    function sync(address currency) external {
        (_synced, _reserves) = (currency, IERC20(currency).balanceOf(address(this)));
    }

    function settle() external payable returns (uint256 paid) {
        paid = _synced == address(0) ? msg.value : IERC20(_synced).balanceOf(address(this)) - _reserves;
        _account(_synced, int256(paid));
        _synced = address(0);
    }

    function take(address currency, address to, uint256 amount) external {
        _account(currency, -int256(amount));
        if (currency != address(0)) return IERC20(currency).safeTransfer(to, amount);
        (bool ok,) = to.call{value: amount}("");
        require(ok);
    }

    function extsload(bytes32 slot) external view returns (bytes32 value) {
        assembly ("memory-safe") {
            value := sload(slot)
        }
    }

    function _account(address currency, int256 change) private {
        int256 before = _delta[currency];
        _delta[currency] = before + change;
        if (before == 0 && change != 0) ++_unsettled;
        if (before != 0 && before + change == 0) --_unsettled;
    }
}
