pragma circom 2.1.0;

// Shielded pool (ported unchanged from the owner's Meridian project): proves "I know the secret behind one leaf of the pool's Merkle tree"
// without saying which leaf, and binds the proof to one recipient, relayer and fee.
//
//   commitment    = Poseidon(nullifier, secret)      (the leaf, posted on deposit)
//   nullifierHash = Poseidon(nullifier)              (posted on withdraw, so a note spends once)
//
// Poseidon comes from circomlib (GPL-3.0), compiled with circom 2.2.3.

include "circomlib/circuits/poseidon.circom";

// Hashes a leaf up to the root, taking the sibling from the left or right at each level.
template MerkleRoot(levels) {
    signal input leaf;
    signal input pathElements[levels];
    signal input pathIndices[levels];   // 0 = we are the left child, 1 = the right child
    signal output root;

    component hashers[levels];
    signal left[levels];
    signal right[levels];
    signal level[levels + 1];
    level[0] <== leaf;

    for (var i = 0; i < levels; i++) {
        pathIndices[i] * (1 - pathIndices[i]) === 0;
        left[i] <== level[i] + pathIndices[i] * (pathElements[i] - level[i]);
        right[i] <== pathElements[i] + pathIndices[i] * (level[i] - pathElements[i]);
        hashers[i] = Poseidon(2);
        hashers[i].inputs[0] <== left[i];
        hashers[i].inputs[1] <== right[i];
        level[i + 1] <== hashers[i].out;
    }
    root <== level[levels];
}

template Withdraw(levels) {
    // Public
    signal input root;
    signal input nullifierHash;
    signal input recipient;
    signal input relayer;
    signal input fee;
    // Private
    signal input nullifier;
    signal input secret;
    signal input pathElements[levels];
    signal input pathIndices[levels];

    component nh = Poseidon(1);
    nh.inputs[0] <== nullifier;
    nh.out === nullifierHash;

    component leaf = Poseidon(2);
    leaf.inputs[0] <== nullifier;
    leaf.inputs[1] <== secret;

    component tree = MerkleRoot(levels);
    tree.leaf <== leaf.out;
    for (var i = 0; i < levels; i++) {
        tree.pathElements[i] <== pathElements[i];
        tree.pathIndices[i] <== pathIndices[i];
    }
    tree.root === root;

    // Unused in the math above, so square them to keep them in the constraint system:
    // a proof made for one recipient, relayer or fee won't verify for another.
    signal recipientSq <== recipient * recipient;
    signal relayerSq <== relayer * relayer;
    signal feeSq <== fee * fee;
}

component main {public [root, nullifierHash, recipient, relayer, fee]} = Withdraw(16);
