// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "../src/AgentRegistry.sol";
import {Limits, Order, PolicyModule, Proof} from "../src/PolicyModule.sol";
import {TrialRegistry} from "../src/TrialRegistry.sol";
import {Base} from "./Base.t.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";

interface ISafeFull {
    function getOwners() external view returns (address[] memory);
    function isModuleEnabled(address module) external view returns (bool);
    function nonce() external view returns (uint256);
    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 nonce
    ) external view returns (bytes32);
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory signatures
    ) external payable returns (bool);
}

/// @dev The whole passkey path: account creation, a grant signed as a Safe transaction, and an approved order.
contract PasskeyTest is Base {
    uint256 constant PASSKEY = uint256(keccak256("passkey"));
    uint256 constant P256_N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;

    address signer;
    address account;

    function _newAgentRegistry() internal override returns (AgentRegistry) {
        return new AgentRegistry(admin, makeAddr("trial reviewer"));
    }

    function setUp() public override {
        vm.setEvmVersion("osaka"); // brings the P-256 precompile at 0x100, as on Robinhood Chain
        super.setUp();
        (uint256 x, uint256 y) = vm.publicKeyP256(PASSKEY);
        (address predicted, address predictedSigner) = factory.predictWithPasskey(x, y, 7);
        account = factory.createWithPasskey(x, y, 7);
        assertEq(account, predicted);
        assertEq(factory.createWithPasskey(x, y, 7), account);
        signer = predictedSigner;
        usdg.mint(account, 5000e6);
    }

    function _passkeySign(uint256 key, bytes32 challenge) internal view returns (bytes memory) {
        bytes memory authData = abi.encodePacked(sha256("localhost"), hex"05", uint32(1));
        string memory fields = '"origin":"http://localhost:5173","crossOrigin":false';
        string memory json = string.concat(
            '{"type":"webauthn.get","challenge":"',
            Base64.encodeURL(abi.encodePacked(challenge)),
            '",',
            fields,
            "}"
        );
        (bytes32 r, bytes32 s) = vm.signP256(key, sha256(abi.encodePacked(authData, sha256(bytes(json)))));
        if (uint256(s) > P256_N / 2) s = bytes32(P256_N - uint256(s));
        bytes memory sig = abi.encode(authData, fields, uint256(r), uint256(s));
        return abi.encodePacked(uint256(uint160(signer)), uint256(65), uint8(0), sig.length, sig);
    }

    function _exec(address to, bytes memory data) internal returns (bytes32 hash) {
        ISafeFull s = ISafeFull(account);
        hash = s.getTransactionHash(to, 0, data, 0, 0, 0, 0, address(0), address(0), s.nonce());
        assertTrue(
            s.execTransaction(
                to, 0, data, 0, 0, 0, 0, address(0), payable(address(0)), _passkeySign(PASSKEY, hash)
            )
        );
    }

    function test_accountIsOwnedByThePasskey() public view {
        address[] memory owners = ISafeFull(account).getOwners();
        assertEq(owners.length, 1);
        assertEq(owners[0], signer);
        assertTrue(ISafeFull(account).isModuleEnabled(address(module)));
    }

    function test_grantApproveAndTrade() public {
        Limits memory l = _limits();
        l.approveEach = true;
        _exec(address(module), abi.encodeCall(module.grant, (agent, "chatgpt", l, new address[](0))));
        uint256 id = module.grantCount();

        Order memory o = _order(id, address(usdg), address(nvda), 200e6);
        o.safe = account;
        Proof memory p;
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));

        p.ownerSig = _passkeySign(uint256(keccak256("someone else")), _trade(o, route));
        vm.prank(agent);
        vm.expectRevert("GS024");
        module.swap(o, p, route);

        p.ownerSig = _passkeySign(PASSKEY, _trade(o, route));
        vm.prank(agent);
        module.swap(o, p, route);
        assertGt(nvda.balanceOf(account), 1.4e18);

        _exec(address(module), abi.encodeCall(module.revoke, (id)));
        o.nonce++;
        p.ownerSig = _passkeySign(PASSKEY, _trade(o, route));
        vm.prank(agent);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        module.swap(o, p, route);
    }

    function test_trialRequiresPasskeyConsentAndStopsSignedOrdersOnRevocation() public {
        TrialRegistry trials = module.trials();
        Limits memory l = _limits();
        l.approveEach = true;
        uint96 budget = 1000e18;
        address[] memory tokens = new address[](1);
        tokens[0] = address(nvda);
        bytes32 id = keccak256("observation");
        bytes32 model = keccak256("rules");
        bytes32 strategy = agents.agentId(account, "model", model);
        _exec(address(agents), abi.encodeCall(agents.register, ("model", model, account, "ipfs://terms")));
        _exec(address(agents), abi.encodeCall(agents.list, (strategy)));
        bytes32 terms = keccak256(abi.encode(id, account, agent, budget, l, tokens));
        vm.startPrank(admin);
        trials.register(id, strategy, model, uint40(WEEKDAY), l.expiry - 1 days, l.expiry, 10);
        trials.admit(id, account, terms);
        vm.stopPrank();
        _exec(address(module), abi.encodeCall(module.joinTrial, (id, agent, budget, l, tokens)));

        uint256 grantId = module.trialGrant(account);
        Order memory o = _order(grantId, address(usdg), address(nvda), 100e6);
        o.safe = account;
        Proof memory p;
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);
        p.executorSig = _sign(agentKey, _execution(module.hashOrder(o), route));
        p.ownerSig = _passkeySign(PASSKEY, _trade(o, route));
        assertGt(module.swap(o, p, route), 0);

        o.nonce++;
        p.executorSig = _sign(agentKey, _execution(module.hashOrder(o), route));
        p.ownerSig = _passkeySign(PASSKEY, _trade(o, route));
        _exec(address(module), abi.encodeCall(module.revoke, (grantId)));
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        module.swap(o, p, route);
        (,, uint256 cash,) = trials.accounts(account);
        assertEq(cash, 900e6);
    }

    function test_ownerWithdraws() public {
        _exec(address(usdg), abi.encodeCall(usdg.transfer, (owner, 5000e6)));
        assertEq(usdg.balanceOf(owner), 5000e6);
    }
}
