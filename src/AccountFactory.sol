// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ISafe, ISafeProxyFactory, IWebAuthnSignerFactory} from "./interfaces/IExternal.sol";

/// @notice Runs inside a new Safe's `setup` to enable the policy module.
contract AccountSetup {
    function enable(address module) external {
        ISafe(address(this)).enableModule(module);
    }
}

/// @notice Creates a one-owner Safe with the policy module enabled. The owner is a wallet or a passkey.
///         For one factory, addresses depend only on the owner and salt, so an account can be funded before it exists.
contract AccountFactory {
    /// @dev Verifier configuration for Safe's WebAuthn signer: the P-256 precompile at 0x100, no fallback contract.
    uint176 public constant P256_PRECOMPILE = uint176(0x100) << 160;

    ISafeProxyFactory public immutable proxyFactory;
    address public immutable singleton;
    address public immutable fallbackHandler;
    IWebAuthnSignerFactory public immutable signerFactory;
    address public immutable module;
    AccountSetup public immutable setup;

    event AccountCreated(address indexed safe, address indexed owner, uint256 salt);

    error UnexpectedAccount(address created);

    constructor(
        ISafeProxyFactory proxyFactory_,
        address singleton_,
        address fallbackHandler_,
        IWebAuthnSignerFactory signerFactory_,
        address module_
    ) {
        proxyFactory = proxyFactory_;
        singleton = singleton_;
        fallbackHandler = fallbackHandler_;
        signerFactory = signerFactory_;
        module = module_;
        setup = new AccountSetup();
    }

    function createWithPasskey(uint256 x, uint256 y, uint256 salt) external returns (address safe) {
        return _create(signerFactory.createSigner(x, y, P256_PRECOMPILE), salt);
    }

    function createWithWallet(address owner, uint256 salt) external returns (address safe) {
        return _create(owner, salt);
    }

    function predictWithPasskey(uint256 x, uint256 y, uint256 salt)
        external
        view
        returns (address safe, address signer)
    {
        signer = signerFactory.getSigner(x, y, P256_PRECOMPILE);
        safe = predict(signer, salt);
    }

    function predict(address owner, uint256 salt) public view returns (address) {
        bytes32 create2Salt = keccak256(abi.encodePacked(keccak256(_initializer(owner)), salt));
        bytes32 codeHash =
            keccak256(abi.encodePacked(proxyFactory.proxyCreationCode(), uint256(uint160(singleton))));
        return address(
            uint160(
                uint256(keccak256(abi.encodePacked(hex"ff", address(proxyFactory), create2Salt, codeHash)))
            )
        );
    }

    /// @dev Returns the existing account if someone already created it, so a race cannot fail a sign-up.
    function _create(address owner, uint256 salt) private returns (address safe) {
        safe = predict(owner, salt);
        if (safe.code.length != 0) return safe;
        address created = proxyFactory.createProxyWithNonce(singleton, _initializer(owner), salt);
        if (created != safe) revert UnexpectedAccount(created);
        emit AccountCreated(safe, owner, salt);
    }

    function _initializer(address owner) private view returns (bytes memory) {
        address[] memory owners = new address[](1);
        owners[0] = owner;
        return abi.encodeCall(
            ISafe.setup,
            (
                owners,
                1,
                address(setup),
                abi.encodeCall(AccountSetup.enable, (module)),
                fallbackHandler,
                address(0),
                0,
                payable(0)
            )
        );
    }
}
