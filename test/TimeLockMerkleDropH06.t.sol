// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH06} from "../src/TimeLockMerkleDropH06.sol";

contract RejectingReceiver {
    receive() external payable {
        revert("reject ETH");
    }
}

/// @dev Its runtime is installed at the fixed owner to exercise an authorized nested sweep.
contract ReenteringOwner {
    TimeLockMerkleDropH06 private immutable _vault;
    bool public attempted;
    bytes4 public rejection;

    constructor(TimeLockMerkleDropH06 vault) {
        _vault = vault;
    }

    receive() external payable {
        attempted = true;
        try _vault.sweepAfterExpiry(payable(address(this))) {
            revert("nested sweep succeeded");
        } catch (bytes memory reason) {
            require(reason.length == 4, "unexpected rejection");
            rejection = bytes4(reason);
        }
    }
}

/// @dev `vault` is the production build, unmodified. No organizer tree for the production root was
///      supplied, so nothing this suite knows can claim on it; it carries every revert, view and sweep
///      test. `fixture` is the same runtime with only the MERKLE_ROOT literal swapped for the root of
///      a four-leaf test tree, so that success paths run through real, non-empty Merkle proofs.
contract TimeLockMerkleDropH06Test is Test {
    TimeLockMerkleDropH06 private vault;
    TimeLockMerkleDropH06 private fixture;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 private constant UNLOCK = 1_798_671_600;
    uint256 private constant EXPIRY = 1_798_758_000;
    bytes32 private constant ROOT = 0x1f4833418ccffecb04d8b2f5f5dece51f13f848687350ad21388c673362c11bb;

    bytes32[] private fixtureLeaves;
    bytes32 private fixtureRoot;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event SweptAfterExpiry(address indexed to, uint256 amount);

    function setUp() public {
        vault = new TimeLockMerkleDropH06();
        for (uint256 i; i < 4; ++i) {
            fixtureLeaves.push(keccak256(bytes.concat(keccak256(abi.encode(i, "TLMD06 test fixture leaf")))));
        }
        (fixtureRoot,) = _rootAndProof(fixtureLeaves, 0);
        fixture = _deployWithRoot(fixtureRoot);
    }

    // ---------------------------------------------------------------- helpers

    function _hashPair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev Sorted-pair tree over a power-of-two leaf list, as OpenZeppelin's verifier expects.
    function _rootAndProof(bytes32[] memory leaves, uint256 position)
        private
        pure
        returns (bytes32 root, bytes32[] memory proof)
    {
        uint256 depth;
        for (uint256 width = leaves.length; width > 1; width >>= 1) {
            ++depth;
        }
        require(leaves.length == uint256(1) << depth, "leaf count must be a power of two");
        proof = new bytes32[](depth);
        bytes32[] memory layer = leaves;
        for (uint256 level; level < depth; ++level) {
            proof[level] = layer[position ^ 1];
            bytes32[] memory next = new bytes32[](layer.length / 2);
            for (uint256 j; j < next.length; ++j) {
                next[j] = _hashPair(layer[2 * j], layer[2 * j + 1]);
            }
            layer = next;
            position >>= 1;
        }
        root = layer[0];
    }

    /// @dev Replaces every 32-byte occurrence of `from` in `code` with `to`.
    function _swapWord(bytes memory code, bytes32 from, bytes32 to) private pure returns (uint256 replaced) {
        for (uint256 i; i + 32 <= code.length;) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == from) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), to)
                }
                ++replaced;
                i += 32;
            } else {
                ++i;
            }
        }
    }

    /// @dev Deploys the production contract (so its constructor runs and its storage is real), then
    ///      re-installs its own runtime with the root literal swapped. Nothing else changes.
    function _deployWithRoot(bytes32 newRoot) private returns (TimeLockMerkleDropH06 patched) {
        patched = new TimeLockMerkleDropH06();
        bytes memory code = address(patched).code;
        assertGt(_swapWord(code, ROOT, newRoot), 0, "production root literal not found in runtime");
        vm.etch(address(patched), code);
        assertEq(patched.MERKLE_ROOT(), newRoot);
    }

    function _leaf(uint256 position) private view returns (bytes32) {
        return fixtureLeaves[position];
    }

    function _proofFor(uint256 position) private view returns (bytes32[] memory proof) {
        (, proof) = _rootAndProof(fixtureLeaves, position);
    }

    function _empty() private pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _assertEmpty(TimeLockMerkleDropH06 target, uint256 index) private view {
        assertFalse(target.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertEmpty(uint256 index) private view {
        _assertEmpty(vault, index);
    }

    function _assertRecord(
        TimeLockMerkleDropH06 target,
        uint256 index,
        address expectedClaimant,
        bytes32 expectedLeaf,
        uint256 timestamp
    ) private view {
        assertTrue(target.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, timestamp);
    }

    // ------------------------------------------------- deployment and fixture

    function test_fixedDeploymentParameters() public view {
        assertEq(vault.owner(), OWNER);
        assertTrue(vault.owner() != address(this));
        assertEq(vault.symbol(), "TLMD06");
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.DROP_HOUR(), 6);
        assertEq(vault.UNLOCK_AT(), UNLOCK);
        assertEq(vault.EXPIRES_AT(), EXPIRY);
        assertEq(EXPIRY - UNLOCK, 1 days);
        assertEq(vault.MERKLE_ROOT(), ROOT);
        assertLe(address(vault).code.length, 24_576);
    }

    function test_fixtureIsProductionRuntimeWithOnlyTheRootSwapped() public view {
        bytes memory code = address(fixture).code;
        assertEq(code.length, address(vault).code.length);
        assertTrue(keccak256(code) != keccak256(address(vault).code));
        assertGt(_swapWord(code, fixtureRoot, ROOT), 0);
        assertEq(keccak256(code), keccak256(address(vault).code));
        assertEq(fixture.owner(), OWNER);
        assertEq(fixture.UNLOCK_AT(), UNLOCK);
        assertEq(fixture.EXPIRES_AT(), EXPIRY);
        assertEq(fixture.DROP_HOUR(), 6);
        assertEq(fixture.MERKLE_ROOT(), fixtureRoot);
        for (uint256 i; i < 4; ++i) {
            assertTrue(fixture.verifyLeaf(_leaf(i), _proofFor(i)));
            assertFalse(vault.verifyLeaf(_leaf(i), _proofFor(i)));
        }
    }

    // ---------------------------------------------------------- window edges

    function test_revertImmediatelyBeforeUnlock() public {
        vm.warp(UNLOCK - 1);
        assertFalse(vault.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        vault.claim(6, ROOT, _empty());
        _assertEmpty(6);
        // A claim that is valid one second later is refused too.
        assertFalse(fixture.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        fixture.claim(6, _leaf(0), _proofFor(0));
        _assertEmpty(fixture, 6);
        vm.warp(UNLOCK);
        fixture.claim(6, _leaf(0), _proofFor(0));
        _assertRecord(fixture, 6, address(this), _leaf(0), UNLOCK);
    }

    function test_claimAtUnlockEmitsExactEvent() public {
        vm.warp(UNLOCK);
        assertTrue(fixture.isWindowOpen());
        vm.expectEmit(true, true, true, true, address(fixture));
        emit DropClaimed(6, 6, address(this), _leaf(2), uint64(UNLOCK));
        fixture.claim(6, _leaf(2), _proofFor(2));
        _assertRecord(fixture, 6, address(this), _leaf(2), UNLOCK);
        assertEq(fixture.totalSupply(), 0);
    }

    function test_claimAtLastValidSecond() public {
        vm.warp(EXPIRY - 1);
        assertTrue(fixture.isWindowOpen());
        fixture.claim(255, _leaf(3), _proofFor(3));
        _assertRecord(fixture, 255, address(this), _leaf(3), EXPIRY - 1);
    }

    function test_revertExactlyAtExpiry() public {
        vm.warp(EXPIRY);
        assertFalse(vault.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        vault.claim(6, ROOT, _empty());
        _assertEmpty(6);
        // A claim that was valid one second earlier is refused too.
        assertFalse(fixture.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        fixture.claim(6, _leaf(0), _proofFor(0));
        _assertEmpty(fixture, 6);
    }

    // ------------------------------------------------- duplicates and ordering

    function test_duplicateCannotOverwriteRecordEvenWithDifferentCaller() public {
        vm.warp(UNLOCK);
        fixture.claim(6, _leaf(0), _proofFor(0));
        vm.warp(UNLOCK + 1);
        vm.prank(makeAddr("other claimant"));
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        fixture.claim(6, _leaf(0), _proofFor(0));
        // A different, equally valid leaf cannot overwrite the index either.
        vm.prank(makeAddr("other claimant"));
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        fixture.claim(6, _leaf(1), _proofFor(1));
        _assertRecord(fixture, 6, address(this), _leaf(0), UNLOCK);
    }

    function test_validationOrder() public {
        vm.warp(UNLOCK);
        fixture.claim(6, _leaf(0), _proofFor(0));
        // AlreadyClaimed precedes InvalidProof.
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        fixture.claim(6, bytes32(0), _empty());
        // The time checks precede both.
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        fixture.claim(6, bytes32(0), _empty());
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        fixture.claim(6, bytes32(0), _empty());
    }

    // ---------------------------------------------------------------- proofs

    /// @dev The reopened defect: OpenZeppelin's verifier returns the leaf itself for a zero-length
    ///      proof, so the public root "verified" against itself and anyone could consume any index.
    function test_publicRootWithEmptyProofCannotClaim() public {
        address stranger = makeAddr("stranger");
        vm.warp(UNLOCK);
        vm.recordLogs();
        vm.startPrank(stranger);
        for (uint256 index; index < 40; ++index) {
            vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
            vault.claim(index, ROOT, _empty());
            vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
            fixture.claim(index, fixtureRoot, _empty());
        }
        vm.stopPrank();
        assertEq(vm.getRecordedLogs().length, 0);
        for (uint256 index; index < 40; ++index) {
            _assertEmpty(vault, index);
            _assertEmpty(fixture, index);
        }
        // The raw view keeps OpenZeppelin's base case, as specified; claim() is the stricter gate.
        assertTrue(vault.verifyLeaf(ROOT, _empty()));
        assertTrue(fixture.verifyLeaf(fixtureRoot, _empty()));
    }

    function test_invalidProofDoesNotConsumeIndexOrEmitEvent() public {
        vm.warp(UNLOCK);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(6, bytes32(0), _empty());
        // A real leaf with another leaf's proof.
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(6, _leaf(0), _proofFor(2));
        // A real proof for a value that is not in the tree.
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(6, keccak256("not a member"), _proofFor(0));
        // A real proof truncated by one level.
        bytes32[] memory truncated = new bytes32[](1);
        truncated[0] = _proofFor(0)[0];
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(6, _leaf(0), truncated);
        // A real proof with one extra element.
        bytes32[] memory extended = new bytes32[](3);
        extended[0] = _proofFor(0)[0];
        extended[1] = _proofFor(0)[1];
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(6, _leaf(0), extended);
        assertEq(vm.getRecordedLogs().length, 0);
        _assertEmpty(fixture, 6);
        // The failed attempts left the index usable.
        fixture.claim(6, _leaf(0), _proofFor(0));
        _assertRecord(fixture, 6, address(this), _leaf(0), UNLOCK);
    }

    function test_nonemptyInvalidProof() public {
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = ROOT;
        assertFalse(vault.verifyLeaf(ROOT, proof));
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(6, ROOT, proof);
        // Fixture proofs mean nothing to the production root.
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(6, _leaf(0), _proofFor(0));
        _assertEmpty(6);
    }

    function test_verificationIndependentOfWindowAndClaimStatus() public {
        vm.warp(0);
        assertTrue(vault.verifyLeaf(ROOT, _empty()));
        assertTrue(fixture.verifyLeaf(_leaf(1), _proofFor(1)));
        vm.warp(UNLOCK);
        fixture.claim(6, _leaf(1), _proofFor(1));
        assertTrue(fixture.verifyLeaf(_leaf(1), _proofFor(1)));
        vm.warp(EXPIRY);
        assertTrue(vault.verifyLeaf(ROOT, _empty()));
        assertTrue(fixture.verifyLeaf(_leaf(1), _proofFor(1)));
        assertFalse(vault.verifyLeaf(bytes32(0), _empty()));
        assertFalse(fixture.verifyLeaf(_leaf(1), _proofFor(0)));
    }

    function test_everyFixtureLeafClaimsWithItsOwnProof() public {
        vm.warp(UNLOCK + 17);
        for (uint256 i; i < 4; ++i) {
            address claimant = makeAddr(string.concat("claimant", vm.toString(i)));
            vm.expectEmit(true, true, true, true, address(fixture));
            emit DropClaimed(6, i, claimant, _leaf(i), uint64(UNLOCK + 17));
            vm.prank(claimant);
            fixture.claim(i, _leaf(i), _proofFor(i));
        }
        for (uint256 i; i < 4; ++i) {
            _assertRecord(fixture, i, makeAddr(string.concat("claimant", vm.toString(i))), _leaf(i), UNLOCK + 17);
        }
        _assertEmpty(fixture, 4);
    }

    // ---------------------------------------------------------------- bitmap

    function test_bitmapWordBoundariesAndMaxIndex() public {
        uint256[7] memory indices = [uint256(0), 1, 254, 255, 256, 257, type(uint256).max];
        vm.warp(UNLOCK);
        for (uint256 i; i < indices.length; ++i) {
            _assertEmpty(fixture, indices[i]);
            fixture.claim(indices[i], _leaf(i % 4), _proofFor(i % 4));
        }
        for (uint256 i; i < indices.length; ++i) {
            _assertRecord(fixture, indices[i], address(this), _leaf(i % 4), UNLOCK);
        }
        _assertEmpty(fixture, 258);
        _assertEmpty(fixture, type(uint256).max - 1);
    }

    // ------------------------------------------- documented residual behaviour

    /// @dev Residual of the specified API: the leaf is opaque, so neither caller nor index is bound.
    function test_suppliedLeafIsNotBoundToCallerOrIndex() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        vm.warp(UNLOCK);
        vm.prank(alice);
        fixture.claim(0, _leaf(0), _proofFor(0));
        vm.prank(bob);
        fixture.claim(1, _leaf(0), _proofFor(0));
        _assertRecord(fixture, 0, alice, _leaf(0), UNLOCK);
        _assertRecord(fixture, 1, bob, _leaf(0), UNLOCK);
    }

    /// @dev Residual of the specified API: with no leaf schema on chain, an interior node and the
    ///      rest of a published proof verify like a leaf. Only the root itself is distinguishable.
    function test_interiorNodeWithShortenedProofIsIndistinguishableFromLeaf() public {
        bytes32 interior = _hashPair(_leaf(0), _leaf(1));
        bytes32[] memory shortened = new bytes32[](1);
        shortened[0] = _proofFor(0)[1];
        vm.warp(UNLOCK);
        fixture.claim(9, interior, shortened);
        _assertRecord(fixture, 9, address(this), interior, UNLOCK);
    }

    // ------------------------------------------------------------ ETH and fees

    function test_claimPaysNoAssetsAndChargesNoFee() public {
        vm.deal(address(fixture), 2 ether);
        vm.warp(UNLOCK);
        uint256 callerBalance = address(this).balance;
        fixture.claim(6, _leaf(0), _proofFor(0));
        assertEq(address(fixture).balance, 2 ether);
        assertEq(address(this).balance, callerBalance);
        assertEq(fixture.totalSupply(), 0);
    }

    function test_claimIsNonpayable() public {
        vm.warp(UNLOCK);
        vm.deal(address(this), 1 ether);
        (bool success,) =
            address(fixture).call{value: 1 wei}(abi.encodeCall(fixture.claim, (6, _leaf(0), _proofFor(0))));
        assertFalse(success);
        _assertEmpty(fixture, 6);
        assertEq(address(fixture).balance, 0);
    }

    function test_optionalNativeDeposit() public {
        vm.deal(address(this), 1 ether);
        (bool success,) = address(vault).call{value: 1 ether}("");
        assertTrue(success);
        assertEq(address(vault).balance, 1 ether);
        _assertEmpty(0);
    }

    function test_sweepBeforeExpiryReverts() public {
        vm.deal(address(vault), 1 ether);
        vm.warp(EXPIRY - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetExpired.selector);
        vault.sweepAfterExpiry(payable(makeAddr("recipient")));
        assertEq(address(vault).balance, 1 ether);
    }

    function test_sweepExactlyAtExpiryTransfersEntireBalanceAndEmits() public {
        address recipient = makeAddr("recipient");
        vm.deal(address(vault), 3 ether);
        vm.warp(EXPIRY);
        vm.expectEmit(true, false, false, true, address(vault));
        emit SweptAfterExpiry(recipient, 3 ether);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(recipient));
        assertEq(address(vault).balance, 0);
        assertEq(recipient.balance, 3 ether);
    }

    function test_sweepCannotBeCalledByDeployer() public {
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH06.Unauthorized.selector);
        vault.sweepAfterExpiry(payable(address(this)));
    }

    function test_invalidSweepRecipients() public {
        vm.warp(EXPIRY);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidRecipient.selector);
        vault.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH06.InvalidRecipient.selector);
        vault.sweepAfterExpiry(payable(address(vault)));
        vm.stopPrank();
    }

    function test_failedSweepPreservesFundsAndAllowsRetry() public {
        RejectingReceiver rejector = new RejectingReceiver();
        address recipient = makeAddr("recipient");
        vm.deal(address(vault), 1 ether);
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH06.SweepFailed.selector);
        vault.sweepAfterExpiry(payable(address(rejector)));
        assertEq(address(vault).balance, 1 ether);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(recipient));
        assertEq(recipient.balance, 1 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_authorizedSweepReentrancyIsRejectedByGuard() public {
        ReenteringOwner implementation = new ReenteringOwner(vault);
        vm.etch(OWNER, address(implementation).code);
        vm.deal(address(vault), 1 ether);
        vm.deal(OWNER, 0);
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(OWNER));
        assertTrue(ReenteringOwner(payable(OWNER)).attempted());
        assertEq(ReenteringOwner(payable(OWNER)).rejection(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_sweepMayRepeatForLaterDonationsAndDoesNotEraseClaims() public {
        address recipient = makeAddr("recipient");
        vm.warp(UNLOCK);
        fixture.claim(6, _leaf(0), _proofFor(0));
        vm.warp(EXPIRY);
        vm.startPrank(OWNER);
        fixture.sweepAfterExpiry(payable(recipient));
        vm.deal(address(fixture), 1 ether);
        fixture.sweepAfterExpiry(payable(recipient));
        vm.stopPrank();
        assertEq(recipient.balance, 1 ether);
        _assertRecord(fixture, 6, address(this), _leaf(0), UNLOCK);
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_constructorNeverChecksTimestamp(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH06 deployed = new TimeLockMerkleDropH06();
        assertEq(deployed.owner(), OWNER);
        assertEq(deployed.MERKLE_ROOT(), ROOT);
    }

    function testFuzz_windowMatchesExactPredicate(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(vault.isWindowOpen(), timestamp >= UNLOCK && timestamp < EXPIRY);
    }

    function testFuzz_claimInWindow(uint256 index, address claimant, uint256 timestamp, uint256 position) public {
        vm.assume(claimant != address(0));
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        position = bound(position, 0, 3);
        vm.warp(timestamp);
        vm.prank(claimant);
        fixture.claim(index, _leaf(position), _proofFor(position));
        _assertRecord(fixture, index, claimant, _leaf(position), timestamp);
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        fixture.claim(index, _leaf(position), _proofFor(position));
        _assertRecord(fixture, index, claimant, _leaf(position), timestamp);
    }

    function testFuzz_distinctIndicesDoNotAlias(uint256 first, uint256 second) public {
        vm.assume(first != second);
        vm.warp(UNLOCK);
        fixture.claim(first, _leaf(0), _proofFor(0));
        _assertEmpty(fixture, second);
        fixture.claim(second, _leaf(1), _proofFor(1));
        _assertRecord(fixture, first, address(this), _leaf(0), UNLOCK);
        _assertRecord(fixture, second, address(this), _leaf(1), UNLOCK);
    }

    function testFuzz_beforeUnlockAlwaysReverts(uint256 timestamp, uint256 index, uint256 position) public {
        timestamp = bound(timestamp, 0, UNLOCK - 1);
        position = bound(position, 0, 3);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        vault.claim(index, ROOT, _empty());
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        fixture.claim(index, _leaf(position), _proofFor(position));
        _assertEmpty(vault, index);
        _assertEmpty(fixture, index);
    }

    function testFuzz_afterExpiryAlwaysReverts(uint256 timestamp, uint256 index, uint256 position) public {
        timestamp = bound(timestamp, EXPIRY, type(uint256).max);
        position = bound(position, 0, 3);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        vault.claim(index, ROOT, _empty());
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        fixture.claim(index, _leaf(position), _proofFor(position));
        _assertEmpty(vault, index);
        _assertEmpty(fixture, index);
    }

    /// @dev No leaf at all, the root included, claims with a zero-length proof, for any caller,
    ///      index or second of the window, on the production root and on the fixture root.
    function testFuzz_emptyProofNeverClaims(bytes32 leaf, uint256 index, address caller, uint256 timestamp, uint8 pick)
        public
    {
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        if (pick % 4 == 0) leaf = ROOT;
        if (pick % 4 == 1) leaf = fixtureRoot;
        if (pick % 4 == 2) leaf = _leaf(pick % 3);
        vm.warp(timestamp);
        vm.startPrank(caller);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(index, leaf, _empty());
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(index, leaf, _empty());
        vm.stopPrank();
        _assertEmpty(vault, index);
        _assertEmpty(fixture, index);
    }

    function testFuzz_arbitraryProofDoesNotConsumeIndex(bytes32 leaf, bytes32[] memory proof, uint256 index) public {
        vm.assume(!MerkleProof.verify(proof, ROOT, leaf) && !MerkleProof.verify(proof, fixtureRoot, leaf));
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(index, leaf, proof);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(index, leaf, proof);
        _assertEmpty(vault, index);
        _assertEmpty(fixture, index);
    }

    function testFuzz_tamperedProofReverts(uint256 position, uint256 level, uint256 flip, uint256 index) public {
        position = bound(position, 0, 3);
        level = bound(level, 0, 1);
        flip = bound(flip, 1, type(uint256).max);
        bytes32[] memory proof = _proofFor(position);
        proof[level] = bytes32(uint256(proof[level]) ^ flip);
        vm.warp(UNLOCK);
        assertFalse(fixture.verifyLeaf(_leaf(position), proof));
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        fixture.claim(index, _leaf(position), proof);
        _assertEmpty(fixture, index);
    }

    /// @dev Trees of 2 to 32 leaves over fuzzed leaf values: every leaf claims with its own proof,
    ///      and the tree's own root never claims with an empty one.
    function testFuzz_randomTreeEveryLeafClaimsOnce(bytes32 seed, uint256 depth, uint256 offset) public {
        depth = bound(depth, 1, 5);
        offset = bound(offset, 0, type(uint256).max - 32);
        bytes32[] memory leaves = new bytes32[](uint256(1) << depth);
        for (uint256 i; i < leaves.length; ++i) {
            leaves[i] = keccak256(abi.encode(seed, i));
        }
        (bytes32 root,) = _rootAndProof(leaves, 0);
        vm.assume(root != ROOT);
        TimeLockMerkleDropH06 drop = _deployWithRoot(root);
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        drop.claim(offset, root, _empty());
        for (uint256 i; i < leaves.length; ++i) {
            (, bytes32[] memory proof) = _rootAndProof(leaves, i);
            assertEq(proof.length, depth);
            assertTrue(drop.verifyLeaf(leaves[i], proof));
            address claimant = address(uint160(uint256(keccak256(abi.encode(seed, "claimant", i)))));
            vm.prank(claimant);
            drop.claim(offset + i, leaves[i], proof);
            _assertRecord(drop, offset + i, claimant, leaves[i], UNLOCK);
            vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
            drop.claim(offset + i, leaves[i], proof);
        }
        _assertEmpty(drop, offset + leaves.length);
    }

    function testFuzz_verifyMatchesOpenZeppelin(bytes32 leaf, bytes32[] memory proof) public view {
        assertEq(vault.verifyLeaf(leaf, proof), MerkleProof.verify(proof, ROOT, leaf));
        assertEq(fixture.verifyLeaf(leaf, proof), MerkleProof.verify(proof, fixtureRoot, leaf));
    }

    function testFuzz_nonOwnerCannotSweep(address caller, uint96 amount) public {
        vm.assume(caller != OWNER);
        vm.deal(address(vault), amount);
        vm.warp(EXPIRY);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH06.Unauthorized.selector);
        vault.sweepAfterExpiry(payable(makeAddr("recipient")));
        assertEq(address(vault).balance, amount);
    }

    function testFuzz_ownerCannotSweepBeforeExpiry(uint256 timestamp) public {
        timestamp = bound(timestamp, 0, EXPIRY - 1);
        vm.warp(timestamp);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetExpired.selector);
        vault.sweepAfterExpiry(payable(makeAddr("recipient")));
    }

    function testFuzz_ownerCanSweepAfterExpiry(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, EXPIRY, type(uint256).max);
        address recipient = makeAddr("recipient");
        vm.deal(address(vault), amount);
        vm.warp(timestamp);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(recipient));
        assertEq(address(vault).balance, 0);
        assertEq(recipient.balance, amount);
    }
}
