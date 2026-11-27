// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Three-level bitmap over 2^24 bin ids, used to find the next bin with liquidity in O(1) words.
library BinTree {
    struct Tree {
        uint256 l2; // bit u set  <=> l1[u] != 0
        mapping(uint256 => uint256) l1; // bit (w & 255) of l1[w >> 8] set <=> l0[w] != 0
        mapping(uint256 => uint256) l0; // bit (id & 255) of l0[id >> 8] set <=> id has liquidity
    }

    function contains(Tree storage t, uint24 id) internal view returns (bool) {
        return (t.l0[id >> 8] >> (id & 255)) & 1 == 1;
    }

    function add(Tree storage t, uint24 id) internal {
        uint256 w = uint256(id) >> 8;
        uint256 before = t.l0[w];
        t.l0[w] = before | (uint256(1) << (id & 255));
        if (before == 0) {
            uint256 u = w >> 8;
            uint256 b1 = t.l1[u];
            t.l1[u] = b1 | (uint256(1) << (w & 255));
            if (b1 == 0) t.l2 |= uint256(1) << u;
        }
    }

    function isEmpty(Tree storage t) internal view returns (bool) {
        return t.l2 == 0;
    }

    /// @return found, id  The largest id strictly below `id` that is set.
    function findBelow(Tree storage t, uint24 id) internal view returns (bool, uint24) {
        uint256 w = uint256(id) >> 8;
        uint256 m = _below(t.l0[w], id & 255);
        if (m != 0) return (true, uint24((w << 8) | _msb(m)));

        uint256 u = w >> 8;
        m = _below(t.l1[u], w & 255);
        if (m == 0) {
            m = _below(t.l2, u);
            if (m == 0) return (false, 0);
            u = _msb(m);
            m = t.l1[u];
        }
        w = (u << 8) | _msb(m);
        return (true, uint24((w << 8) | _msb(t.l0[w])));
    }

    /// @return found, id  The smallest id strictly above `id` that is set.
    function findAbove(Tree storage t, uint24 id) internal view returns (bool, uint24) {
        uint256 w = uint256(id) >> 8;
        uint256 m = _above(t.l0[w], id & 255);
        if (m != 0) return (true, uint24((w << 8) | _lsb(m)));

        uint256 u = w >> 8;
        m = _above(t.l1[u], w & 255);
        if (m == 0) {
            m = _above(t.l2, u);
            if (m == 0) return (false, 0);
            u = _lsb(m);
            m = t.l1[u];
        }
        w = (u << 8) | _lsb(m);
        return (true, uint24((w << 8) | _lsb(t.l0[w])));
    }

    function _below(uint256 bits, uint256 pos) private pure returns (uint256) {
        return pos == 0 ? 0 : bits & ((uint256(1) << pos) - 1);
    }

    function _above(uint256 bits, uint256 pos) private pure returns (uint256) {
        return pos == 255 ? 0 : (bits >> (pos + 1)) << (pos + 1);
    }

    function _msb(uint256 x) private pure returns (uint256) {
        return Math.log2(x);
    }

    function _lsb(uint256 x) private pure returns (uint256) {
        unchecked {
            return Math.log2(x & (~x + 1));
        }
    }
}
