// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {PoseidonT3} from "../libraries/PoseidonT3.sol";

/// The PLONK verifier snarkjs generates for circuits/withdraw.circom.
interface IWithdrawVerifier {
    function verifyProof(uint256[24] calldata proof, uint256[5] calldata pub) external view returns (bool);
}

/// @notice Fixed-size private transfers for one token. Anyone deposits exactly `denomination`
/// with a commitment (a Poseidon hash of two secrets they keep). Later, whoever holds those
/// secrets withdraws the same amount to any address with a zero-knowledge proof that the
/// commitment is somewhere in the pool, without saying which one. A nullifier hash, also
/// derived from the secrets, makes each deposit withdrawable once.
///
/// Privacy comes from the crowd: a withdrawal can be linked to nothing finer than "one of the
/// deposits made before it". Proofs are PLONK over the public Perpetual Powers of Tau ceremony, so
/// there is no circuit-specific setup anyone could have kept secrets from.
///
/// Ported from the owner's Meridian project. The owner can pause deposits only; withdrawals never stop.
/// See docs/INVARIANTS.md (items 37–40).
contract ShieldedPool is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// BN254 scalar field; every public input and tree node must be below it.
    uint256 public constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint32 public constant LEVELS = 16;
    uint32 public constant ROOT_HISTORY = 30;
    /// The empty leaf: keccak256("tessel") reduced into the field.
    uint256 public constant ZERO_LEAF = uint256(keccak256("tessel")) % FIELD;

    IERC20 public immutable token;
    uint256 public immutable denomination;
    IWithdrawVerifier public immutable verifier;
    /// Most deposits this pool accepts (at most 2^LEVELS); caps what a bug could reach while new.
    uint256 public immutable maxDeposits;

    /// zeros[i] is the root of an empty subtree of height i.
    uint256[LEVELS + 1] public zeros;
    uint256[LEVELS] public filledSubtrees;
    uint256[ROOT_HISTORY] public roots;
    uint32 public currentRootIndex;

    /// Every commitment in deposit order, so a wallet can rebuild the tree from one contract read
    /// instead of scanning logs.
    uint256[] public commitments;
    mapping(uint256 => bool) public committed;
    mapping(uint256 => bool) public spent;

    event Deposit(uint256 indexed commitment, uint32 leafIndex, uint256 timestamp);
    event Withdrawal(address to, uint256 nullifierHash, address indexed relayer, uint256 fee);

    error AlreadyCommitted();
    error OutsideField();
    error PoolFull();
    error WrongAmount();
    error AlreadySpent();
    error UnknownRoot();
    error BadProof();
    error BadFee();
    error ZeroRecipient();

    constructor(
        IERC20 token_,
        uint256 denomination_,
        IWithdrawVerifier verifier_,
        uint256 maxDeposits_,
        address owner_
    ) Ownable(owner_) {
        require(maxDeposits_ > 0 && maxDeposits_ <= 2 ** LEVELS, "maxDeposits");
        maxDeposits = maxDeposits_;
        require(denomination_ > 0, "denomination");
        token = token_;
        denomination = denomination_;
        verifier = verifier_;
        uint256 z = ZERO_LEAF;
        for (uint32 i = 0; i < LEVELS; i++) {
            zeros[i] = z;
            filledSubtrees[i] = z;
            z = PoseidonT3.hash([z, z]);
        }
        zeros[LEVELS] = z;
        roots[0] = z;
    }

    function deposit(uint256 commitment) external whenNotPaused nonReentrant returns (uint32 leafIndex) {
        if (commitment >= FIELD) revert OutsideField();
        if (committed[commitment]) revert AlreadyCommitted();
        committed[commitment] = true;
        leafIndex = _insert(commitment);

        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), denomination);
        if (token.balanceOf(address(this)) - before != denomination) revert WrongAmount();
        emit Deposit(commitment, leafIndex, block.timestamp);
    }

    /// @param proof the PLONK proof, in the order the generated verifier takes it (24 words).
    /// @param fee paid to `relayer` out of the denomination; the rest goes to `recipient`.
    function withdraw(
        uint256[24] calldata proof,
        uint256 root,
        uint256 nullifierHash,
        address recipient,
        address relayer,
        uint256 fee
    ) external nonReentrant {
        if (recipient == address(0)) revert ZeroRecipient();
        if (fee > denomination || (relayer == address(0) && fee != 0)) revert BadFee();
        if (nullifierHash >= FIELD) revert OutsideField();
        if (spent[nullifierHash]) revert AlreadySpent();
        if (!isKnownRoot(root)) revert UnknownRoot();
        uint256[5] memory pub = [root, nullifierHash, uint256(uint160(recipient)), uint256(uint160(relayer)), fee];
        if (!verifier.verifyProof(proof, pub)) revert BadProof();

        spent[nullifierHash] = true;
        token.safeTransfer(recipient, denomination - fee);
        if (fee > 0) token.safeTransfer(relayer, fee);
        emit Withdrawal(recipient, nullifierHash, relayer, fee);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function isKnownRoot(uint256 root) public view returns (bool) {
        if (root == 0) return false;
        uint32 i = currentRootIndex;
        for (uint32 n = 0; n < ROOT_HISTORY; n++) {
            if (roots[i] == root) return true;
            i = i == 0 ? ROOT_HISTORY - 1 : i - 1;
        }
        return false;
    }

    function latestRoot() external view returns (uint256) {
        return roots[currentRootIndex];
    }

    function commitmentCount() external view returns (uint256) {
        return commitments.length;
    }

    /// A page of commitments, for wallets rebuilding the tree.
    function getCommitments(uint256 from, uint256 count) external view returns (uint256[] memory page) {
        uint256 n = commitments.length;
        if (from >= n) return new uint256[](0);
        if (count > n - from) count = n - from;
        page = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            page[i] = commitments[from + i];
        }
    }

    function _insert(uint256 leaf) internal returns (uint32 index) {
        uint256 next = commitments.length;
        if (next >= maxDeposits) revert PoolFull();
        index = uint32(next);
        commitments.push(leaf);

        uint256 node = leaf;
        uint32 i = index;
        for (uint32 level = 0; level < LEVELS; level++) {
            if (i % 2 == 0) {
                filledSubtrees[level] = node;
                node = PoseidonT3.hash([node, zeros[level]]);
            } else {
                node = PoseidonT3.hash([filledSubtrees[level], node]);
            }
            i /= 2;
        }
        currentRootIndex = (currentRootIndex + 1) % ROOT_HISTORY;
        roots[currentRootIndex] = node;
    }
}
