// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @notice Test token for the local chain only. Anyone may mint 1,000 with `faucet()`.
contract LocalToken is ERC20 {
    uint8 private immutable _d;

    constructor(string memory n, string memory s, uint8 d, address to, uint256 supply) ERC20(n, s) {
        _d = d;
        _mint(to, supply);
    }

    function decimals() public view override returns (uint8) {
        return _d;
    }

    function faucet() external {
        _mint(msg.sender, 1_000 * 10 ** _d);
    }
}

/// @notice Local USDG (6 decimals) with EIP-3009 `transferWithAuthorization` like USDG on Robinhood Chain,
/// using the same EIP-712 domain ("Global Dollar", version "1"; matches the USDG DOMAIN_SEPARATOR on chain 4663,
/// checked 2026-09-30 for Sailbound), so x402 payments run locally with exactly the code used on mainnet.
contract LocalUSDG is LocalToken, EIP712 {
    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );

    mapping(address => mapping(bytes32 => bool)) private _authorizationStates;

    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);

    error InvalidSignature();
    error AuthorizationNotYetValid();
    error AuthorizationExpired();
    error AuthorizationUsedAlready();

    constructor(address to, uint256 supply) LocalToken("Local USDG", "USDG", 6, to, supply) EIP712("Global Dollar", "1") {}

    // solhint-disable-next-line func-name-mixedcase
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool) {
        return _authorizationStates[authorizer][nonce];
    }

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (block.timestamp <= validAfter) revert AuthorizationNotYetValid();
        if (block.timestamp >= validBefore) revert AuthorizationExpired();
        if (_authorizationStates[from][nonce]) revert AuthorizationUsedAlready();
        bytes32 digest = _hashTypedDataV4(
            keccak256(abi.encode(TRANSFER_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce))
        );
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, v, r, s);
        if (err != ECDSA.RecoverError.NoError || signer != from) revert InvalidSignature();
        _authorizationStates[from][nonce] = true;
        emit AuthorizationUsed(from, nonce);
        _transfer(from, to, value);
    }
}

/// @notice Local WETH: a LocalToken that also wraps and unwraps ETH 1:1, like WETH on Robinhood Chain (`deposit()`,
/// `withdraw(uint256)`), so the app's ETH flows run locally. Faucet and initial supply are not backed by ETH: unwrapping
/// works up to the ETH wrapped here.
contract LocalWETH is LocalToken {
    event Deposit(address indexed dst, uint256 wad);
    event Withdrawal(address indexed src, uint256 wad);

    constructor(address to, uint256 supply) LocalToken("Local Wrapped Ether", "WETH", 18, to, supply) {}

    receive() external payable {
        deposit();
    }

    function deposit() public payable {
        _mint(msg.sender, msg.value);
        emit Deposit(msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        _burn(msg.sender, wad);
        (bool ok,) = msg.sender.call{value: wad}("");
        require(ok, "ETH transfer failed");
        emit Withdrawal(msg.sender, wad);
    }
}

/// @notice Stand-in for the TESSEL platform token on anvil and testnet only: a LocalToken whose holders can burn their own
/// tokens, so `TesselBuyback` lowers the supply the same way it would with a burnable mainnet token.
contract LocalBurnableToken is LocalToken {
    constructor(string memory n, string memory s, address to, uint256 supply) LocalToken(n, s, 18, to, supply) {}

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }
}
