// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "./AgentRegistry.sol";
import {PriceGuard} from "./PriceGuard.sol";
import {SwapRouter} from "./SwapRouter.sol";
import {UniverseRegistry} from "./UniverseRegistry.sol";
import {IFeeRouter} from "./interfaces/ICallside.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @notice Receives trading and follow fees and reserves each builder's share. The remaining split is 80/10/5/5
///         between operations, treasury and two reserved destinations. The treasury receives the last two shares
///         until those destinations are assigned. The keeper can convert other cash into USDG at most 0.5% below
///         the reference.
contract FeeRouter is IFeeRouter, Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant OPERATIONS_BPS = 8000;
    uint256 public constant TREASURY_BPS = 1000;
    uint256 public constant RESERVE_A_BPS = 500;
    uint256 private constant BPS = 10_000;
    uint256 private constant MAX_CONVERT_LOSS_BPS = 50;

    IERC20 public immutable usdg;
    AgentRegistry public immutable agents;

    address public operations;
    address public treasury;
    address public reserveA;
    address public reserveB;

    SwapRouter public router;
    PriceGuard public guard;
    address public keeper;

    mapping(address => bool) public isModule;
    mapping(address token => uint256) public owed;
    mapping(bytes32 agent => mapping(address token => uint256)) public agentBalance;

    event ModuleSet(address indexed module, bool active);
    event DestinationsSet(address operations, address treasury, address reserveA, address reserveB);
    event ConversionSet(SwapRouter router, PriceGuard guard, address keeper);
    event AgentCredited(bytes32 indexed agent, address indexed token, uint256 amount);
    event AgentClaimed(bytes32 indexed agent, address indexed token, address to, uint256 amount);
    event Routed(uint256 operations, uint256 treasury, uint256 reserveA, uint256 reserveB);
    event Converted(address indexed token, uint256 amountIn, uint256 usdgOut);

    error NotModule();
    error NotKeeper();
    error BadValue();
    error Underfunded();
    error BadPrice();

    constructor(
        address owner_,
        IERC20 usdg_,
        AgentRegistry agents_,
        address operations_,
        address treasury_,
        address reserveA_,
        address reserveB_
    ) Ownable(owner_) {
        usdg = usdg_;
        agents = agents_;
        _setDestinations(operations_, treasury_, reserveA_, reserveB_);
    }

    error OwnershipRequired();

    function renounceOwnership() public pure override {
        revert OwnershipRequired();
    }

    function setModule(address module, bool active) external onlyOwner {
        isModule[module] = active;
        emit ModuleSet(module, active);
    }

    function setDestinations(address operations_, address treasury_, address reserveA_, address reserveB_)
        external
        onlyOwner
    {
        _setDestinations(operations_, treasury_, reserveA_, reserveB_);
    }

    /// @notice Where and by whom fees in other cash are turned into USDG. Until this is set, they stay here.
    function setConversion(SwapRouter router_, PriceGuard guard_, address keeper_) external onlyOwner {
        router = router_;
        guard = guard_;
        keeper = keeper_;
        emit ConversionSet(router_, guard_, keeper_);
    }

    /// @dev Called by the module after it has moved the fee here.
    function creditAgent(bytes32 agent, address token, uint256 amount) external {
        if (!isModule[msg.sender]) revert NotModule();
        owed[token] += amount;
        if (IERC20(token).balanceOf(address(this)) < owed[token]) revert Underfunded();
        agentBalance[agent][token] += amount;
        emit AgentCredited(agent, token, amount);
    }

    /// @notice Pays an agent's fees to the payout address its builder registered. Anyone may trigger it.
    function claim(bytes32 agent, address token) external nonReentrant returns (uint256 amount) {
        amount = agentBalance[agent][token];
        agentBalance[agent][token] = 0;
        owed[token] -= amount;
        address to = agents.payoutOf(agent);
        emit AgentClaimed(agent, token, to, amount);
        IERC20(token).safeTransfer(to, amount);
    }

    /// @notice Splits `amount` of the USDG held here, leaving agents' balances untouched.
    function route(uint256 amount) external nonReentrant {
        if (amount == 0 || amount > routable(address(usdg))) revert BadValue();
        uint256 toOperations = amount * OPERATIONS_BPS / BPS;
        uint256 toTreasury = amount * TREASURY_BPS / BPS;
        uint256 toReserveA = amount * RESERVE_A_BPS / BPS;
        uint256 toReserveB = amount - toOperations - toTreasury - toReserveA;
        emit Routed(toOperations, toTreasury, toReserveA, toReserveB);
        usdg.safeTransfer(operations, toOperations);
        usdg.safeTransfer(treasury, toTreasury);
        usdg.safeTransfer(reserveA, toReserveA);
        usdg.safeTransfer(reserveB, toReserveB);
    }

    /// @notice Turns fees collected in another cash token into USDG, at no worse than 0.5% under the reference.
    function convert(address token, uint256 amountIn, bytes calldata route_) external nonReentrant {
        if (msg.sender != keeper && msg.sender != owner()) revert NotKeeper();
        if (token == address(usdg) || amountIn == 0 || amountIn > routable(token)) {
            revert BadValue();
        }
        UniverseRegistry registry = guard.registry();
        uint256 valueUsd = amountIn * guard.cashPrice(token) / 10 ** registry.cashInfo(token).decimals;

        uint256 before = usdg.balanceOf(address(this));
        IERC20(token).safeTransfer(address(router), amountIn);
        router.swap(token, address(usdg), amountIn, address(this), route_);
        uint256 got = usdg.balanceOf(address(this)) - before;
        uint256 gotUsd =
            got * guard.cashPrice(address(usdg)) / 10 ** registry.cashInfo(address(usdg)).decimals;
        if (gotUsd * BPS < valueUsd * (BPS - MAX_CONVERT_LOSS_BPS)) revert BadPrice();
        emit Converted(token, amountIn, got);
    }

    function routable(address token) public view returns (uint256) {
        return IERC20(token).balanceOf(address(this)) - owed[token];
    }

    function _setDestinations(address operations_, address treasury_, address reserveA_, address reserveB_)
        private
    {
        if (
            operations_ == address(0) || treasury_ == address(0) || reserveA_ == address(0)
                || reserveB_ == address(0)
        ) revert BadValue();
        operations = operations_;
        treasury = treasury_;
        reserveA = reserveA_;
        reserveB = reserveB_;
        emit DestinationsSet(operations_, treasury_, reserveA_, reserveB_);
    }
}
