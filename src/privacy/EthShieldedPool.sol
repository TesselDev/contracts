// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {PoseidonT3} from "../libraries/PoseidonT3.sol";
import {IWithdrawVerifier} from "./ShieldedPool.sol";

/// @notice ShieldedPool for native ETH: anyone deposits exactly `denomination` wei with a commitment; whoever holds its
/// secrets withdraws the same amount as ETH to any address with a zero-knowledge proof that the commitment is in the
/// pool, without saying which one. Paying out native ETH matters here: a fresh recipient can spend it on gas at once,
/// where WETH would leave it stuck without gas to unwrap.
///
/// Same circuit (circuits/withdraw.circom), verifier and tree as ShieldedPool; only the asset differs. The proof binds
/// root, nullifier, recipient, relayer and fee, so whoever submits it cannot redirect the ETH. The owner can pause
/// deposits only; withdrawals never stop. See docs/INVARIANTS.md (items 36–39 and 57).
contract EthShieldedPool is Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint32 public constant LEVELS = 16;
    uint32 public constant ROOT_HISTORY = 30;
    /// The empty leaf: keccak256("tessel") reduced into the field (same as ShieldedPool, so the app's tree code is shared).
    uint256 public constant ZERO_LEAF = uint256(keccak256("tessel")) % FIELD;

    uint256 public immutable denomination;
    IWithdrawVerifier public immutable verifier;
    uint256 public immutable maxDeposits;

    uint256[LEVELS + 1] public zeros;
    uint256[LEVELS] public filledSubtrees;
    uint256[ROOT_HISTORY] public roots;
    uint32 public currentRootIndex;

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
    error EthSendFailed();

    constructor(uint256 denomination_, IWithdrawVerifier verifier_, uint256 maxDeposits_, address owner_) Ownable(owner_) {
        require(maxDeposits_ > 0 && maxDeposits_ <= 2 ** LEVELS, "maxDeposits");
        require(denomination_ > 0, "denomination");
        maxDeposits = maxDeposits_;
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

    function deposit(uint256 commitment) external payable whenNotPaused nonReentrant returns (uint32 leafIndex) {
        if (msg.value != denomination) revert WrongAmount();
        if (commitment >= FIELD) revert OutsideField();
        if (committed[commitment]) revert AlreadyCommitted();
        committed[commitment] = true;
        leafIndex = _insert(commitment);
        emit Deposit(commitment, leafIndex, block.timestamp);
    }

    /// @param proof the PLONK proof, in the order the generated verifier takes it (24 words).
    /// @param fee paid to `relayer` out of the denomination, in ETH; the rest goes to `recipient`.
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
        _send(recipient, denomination - fee);
        if (fee > 0) _send(relayer, fee);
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

    function getCommitments(uint256 from, uint256 count) external view returns (uint256[] memory page) {
        uint256 n = commitments.length;
        if (from >= n) return new uint256[](0);
        if (count > n - from) count = n - from;
        page = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            page[i] = commitments[from + i];
        }
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthSendFailed();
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
