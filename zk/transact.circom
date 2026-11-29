pragma circom 2.1.0;

// Private LP (docs/PRIVATE-LP.md): spends two notes and creates two, for at most two tokens, and binds the proof to
// one action (extDataHash). Written for Tessel; the Merkle template is the one in withdraw.circom.
//
//   owner         = Poseidon(pubKey, blinding)                 fresh per note, so notes of one key do not link
//   pubKey        = Poseidon(privKey)
//   commitment    = Poseidon(Poseidon(token, amount), owner)   the leaf; the contract can build it from `owner` alone
//   nullifier     = Poseidon(commitment, leafIndex, privKey)   posted when the note is spent
//
// A position is a note whose token is its vault address and whose amount is 1 (only the contract creates those).
// Balance, per token: sum(inputs) + publicAmount = sum(outputs). publicAmount is a field element; the contract only
// accepts 0 or a negative value (p - x), so a transaction can move value out but never create it.
//
// Poseidon comes from circomlib (GPL-3.0).

include "circomlib/circuits/poseidon.circom";
include "circomlib/circuits/comparators.circom";
include "circomlib/circuits/bitify.circom";

template MerkleRoot(levels) {
    signal input leaf;
    signal input pathElements[levels];
    signal input pathIndices[levels];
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

template Commitment() {
    signal input token;
    signal input amount;
    signal input owner;
    signal output out;
    component ta = Poseidon(2);
    ta.inputs[0] <== token;
    ta.inputs[1] <== amount;
    component c = Poseidon(2);
    c.inputs[0] <== ta.out;
    c.inputs[1] <== owner;
    out <== c.out;
}

template Transact(levels, nIns, nOuts) {
    // Public
    signal input root;
    signal input tokenA;
    signal input tokenB;
    signal input publicAmountA;
    signal input publicAmountB;
    signal input extDataHash;
    signal input inNullifier[nIns];
    signal input outCommitment[nOuts];

    // Private: inputs
    signal input inPrivKey[nIns];
    signal input inToken[nIns];
    signal input inAmount[nIns];
    signal input inBlinding[nIns];
    signal input inPathIndex[nIns];          // leaf index; its bits are the path
    signal input inPathElements[nIns][levels];
    // Private: outputs
    signal input outToken[nOuts];
    signal input outAmount[nOuts];
    signal input outOwner[nOuts];            // Poseidon(pubKey, blinding) of whoever receives the note

    // The two tokens differ, so every note is counted for exactly one of them.
    component same = IsEqual();
    same.in[0] <== tokenA;
    same.in[1] <== tokenB;
    same.out === 0;

    signal sumInA[nIns + 1];
    signal sumInB[nIns + 1];
    sumInA[0] <== 0;
    sumInB[0] <== 0;

    component inPub[nIns];
    component inOwner[nIns];
    component inCommit[nIns];
    component inNull[nIns];
    component inBits[nIns];
    component inTree[nIns];
    component inRange[nIns];
    component inIsA[nIns];
    component inRootOk[nIns];
    signal inA[nIns];

    for (var i = 0; i < nIns; i++) {
        inRange[i] = Num2Bits(248);
        inRange[i].in <== inAmount[i];

        (inToken[i] - tokenA) * (inToken[i] - tokenB) === 0;

        inPub[i] = Poseidon(1);
        inPub[i].inputs[0] <== inPrivKey[i];
        inOwner[i] = Poseidon(2);
        inOwner[i].inputs[0] <== inPub[i].out;
        inOwner[i].inputs[1] <== inBlinding[i];

        inCommit[i] = Commitment();
        inCommit[i].token <== inToken[i];
        inCommit[i].amount <== inAmount[i];
        inCommit[i].owner <== inOwner[i].out;

        inNull[i] = Poseidon(3);
        inNull[i].inputs[0] <== inCommit[i].out;
        inNull[i].inputs[1] <== inPathIndex[i];
        inNull[i].inputs[2] <== inPrivKey[i];
        inNull[i].out === inNullifier[i];

        inBits[i] = Num2Bits(levels);
        inBits[i].in <== inPathIndex[i];
        inTree[i] = MerkleRoot(levels);
        inTree[i].leaf <== inCommit[i].out;
        for (var j = 0; j < levels; j++) {
            inTree[i].pathElements[j] <== inPathElements[i][j];
            inTree[i].pathIndices[j] <== inBits[i].out[j];
        }
        // A note with amount 0 is padding: it needs no place in the tree. Any other note must be in it.
        inRootOk[i] = ForceEqualIfEnabled();
        inRootOk[i].in[0] <== root;
        inRootOk[i].in[1] <== inTree[i].root;
        inRootOk[i].enabled <== inAmount[i];

        inIsA[i] = IsEqual();
        inIsA[i].in[0] <== inToken[i];
        inIsA[i].in[1] <== tokenA;
        inA[i] <== inIsA[i].out * inAmount[i];
        sumInA[i + 1] <== sumInA[i] + inA[i];
        sumInB[i + 1] <== sumInB[i] + inAmount[i] - inA[i];
    }

    // Two inputs may not be the same note.
    component diff[nIns * nIns];
    for (var i = 0; i < nIns - 1; i++) {
        for (var k = i + 1; k < nIns; k++) {
            diff[i * nIns + k] = IsEqual();
            diff[i * nIns + k].in[0] <== inNullifier[i];
            diff[i * nIns + k].in[1] <== inNullifier[k];
            diff[i * nIns + k].out === 0;
        }
    }

    signal sumOutA[nOuts + 1];
    signal sumOutB[nOuts + 1];
    sumOutA[0] <== 0;
    sumOutB[0] <== 0;
    component outCommit[nOuts];
    component outRange[nOuts];
    component outIsA[nOuts];
    signal outA[nOuts];

    for (var i = 0; i < nOuts; i++) {
        outRange[i] = Num2Bits(248);
        outRange[i].in <== outAmount[i];

        (outToken[i] - tokenA) * (outToken[i] - tokenB) === 0;

        outCommit[i] = Commitment();
        outCommit[i].token <== outToken[i];
        outCommit[i].amount <== outAmount[i];
        outCommit[i].owner <== outOwner[i];
        outCommit[i].out === outCommitment[i];

        outIsA[i] = IsEqual();
        outIsA[i].in[0] <== outToken[i];
        outIsA[i].in[1] <== tokenA;
        outA[i] <== outIsA[i].out * outAmount[i];
        sumOutA[i + 1] <== sumOutA[i] + outA[i];
        sumOutB[i + 1] <== sumOutB[i] + outAmount[i] - outA[i];
    }

    sumInA[nIns] + publicAmountA === sumOutA[nOuts];
    sumInB[nIns] + publicAmountB === sumOutB[nOuts];

    // Not used in the math above: square it so a proof made for one action does not verify for another.
    signal extSq <== extDataHash * extDataHash;
}

component main {public [root, tokenA, tokenB, publicAmountA, publicAmountB, extDataHash, inNullifier, outCommitment]} = Transact(20, 2, 2);
