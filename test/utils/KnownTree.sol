// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH06} from "../../src/TimeLockMerkleDropH06.sol";

/// @notice A Merkle tree whose members are known, and the vault's own runtime carrying its root.
abstract contract KnownTree is Test {
    bytes32 internal constant PRODUCTION_ROOT = 0x1f4833418ccffecb04d8b2f5f5dece51f13f848687350ad21388c673362c11bb;
    uint256 internal constant LEAVES = 6;

    function _leaf(uint256 i) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode("simsanta test leaf", i))));
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    /// @dev Six leaves: 0..3 are three levels down, 4 and 5 two, so proofs differ in length.
    function _tree() internal pure returns (bytes32 root, bytes32[][] memory proofs) {
        bytes32 n01 = _pair(_leaf(0), _leaf(1));
        bytes32 n23 = _pair(_leaf(2), _leaf(3));
        bytes32 n45 = _pair(_leaf(4), _leaf(5));
        bytes32 n0123 = _pair(n01, n23);
        root = _pair(n0123, n45);
        proofs = new bytes32[][](LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            proofs[i] = new bytes32[](i < 4 ? 3 : 2);
            proofs[i][0] = _leaf(i ^ 1);
            if (i < 4) {
                proofs[i][1] = i < 2 ? n23 : n01;
                proofs[i][2] = n45;
            } else {
                proofs[i][1] = n0123;
            }
        }
    }

    /// @dev No member of the production tree was supplied, so no non-empty production proof exists here.
    ///      This is the vault's own compiled runtime with only the 32-byte root constant exchanged for
    ///      the root of a tree whose members are known; every other byte is what gets deployed.
    function _vaultWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH06 patched) {
        patched = new TimeLockMerkleDropH06();
        bytes memory code = address(patched).code;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word != PRODUCTION_ROOT) continue;
            assembly ("memory-safe") {
                mstore(add(add(code, 32), i), root)
            }
            ++replaced;
        }
        assertGt(replaced, 0, "root constant not found in runtime");
        vm.etch(address(patched), code);
        assertEq(patched.MERKLE_ROOT(), root);
    }
}
