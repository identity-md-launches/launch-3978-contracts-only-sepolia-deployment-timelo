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

contract TimeLockMerkleDropH06Test is Test {
    TimeLockMerkleDropH06 private vault;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 private constant UNLOCK = 1_798_671_600;
    uint256 private constant EXPIRY = 1_798_758_000;
    bytes32 private constant ROOT = 0x1f4833418ccffecb04d8b2f5f5dece51f13f848687350ad21388c673362c11bb;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event SweptAfterExpiry(address indexed to, uint256 amount);

    function setUp() public {
        vault = new TimeLockMerkleDropH06();
    }

    function _proof() private pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _assertEmpty(uint256 index) private view {
        assertFalse(vault.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(uint256 index, address expectedClaimant, uint256 timestamp) private view {
        assertTrue(vault.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, timestamp);
    }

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

    function test_revertImmediatelyBeforeUnlock() public {
        vm.warp(UNLOCK - 1);
        assertFalse(vault.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        vault.claim(6, ROOT, _proof());
        _assertEmpty(6);
    }

    function test_claimAtUnlockEmitsExactEvent() public {
        vm.warp(UNLOCK);
        assertTrue(vault.isWindowOpen());
        vm.expectEmit(true, true, true, true, address(vault));
        emit DropClaimed(6, 6, address(this), ROOT, uint64(UNLOCK));
        vault.claim(6, ROOT, _proof());
        _assertRecord(6, address(this), UNLOCK);
        assertEq(vault.totalSupply(), 0);
    }

    function test_claimAtLastValidSecond() public {
        vm.warp(EXPIRY - 1);
        assertTrue(vault.isWindowOpen());
        vault.claim(255, ROOT, _proof());
        _assertRecord(255, address(this), EXPIRY - 1);
    }

    function test_revertExactlyAtExpiry() public {
        vm.warp(EXPIRY);
        assertFalse(vault.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        vault.claim(6, ROOT, _proof());
        _assertEmpty(6);
    }

    function test_duplicateCannotOverwriteRecordEvenWithDifferentCaller() public {
        vm.warp(UNLOCK);
        vault.claim(6, ROOT, _proof());
        vm.warp(UNLOCK + 1);
        vm.prank(makeAddr("other claimant"));
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        vault.claim(6, ROOT, _proof());
        _assertRecord(6, address(this), UNLOCK);
    }

    function test_validationOrder() public {
        vm.warp(UNLOCK);
        vault.claim(6, ROOT, _proof());
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        vault.claim(6, bytes32(0), _proof());
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        vault.claim(6, bytes32(0), _proof());
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        vault.claim(6, bytes32(0), _proof());
    }

    function test_invalidProofDoesNotConsumeIndexOrEmitEvent() public {
        vm.warp(UNLOCK);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(6, bytes32(0), _proof());
        assertEq(vm.getRecordedLogs().length, 0);
        _assertEmpty(6);
        vault.claim(6, ROOT, _proof());
        _assertRecord(6, address(this), UNLOCK);
    }

    function test_nonemptyInvalidProof() public {
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = ROOT;
        assertFalse(vault.verifyLeaf(ROOT, proof));
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(6, ROOT, proof);
        _assertEmpty(6);
    }

    function test_verificationIndependentOfWindowAndClaimStatus() public {
        vm.warp(0);
        assertTrue(vault.verifyLeaf(ROOT, _proof()));
        vm.warp(UNLOCK);
        vault.claim(6, ROOT, _proof());
        assertTrue(vault.verifyLeaf(ROOT, _proof()));
        vm.warp(EXPIRY);
        assertTrue(vault.verifyLeaf(ROOT, _proof()));
        assertFalse(vault.verifyLeaf(bytes32(0), _proof()));
    }

    function test_bitmapWordBoundariesAndMaxIndex() public {
        uint256[7] memory indices = [uint256(0), 1, 254, 255, 256, 257, type(uint256).max];
        vm.warp(UNLOCK);
        for (uint256 i; i < indices.length; ++i) {
            _assertEmpty(indices[i]);
            vault.claim(indices[i], ROOT, _proof());
        }
        for (uint256 i; i < indices.length; ++i) {
            _assertRecord(indices[i], address(this), UNLOCK);
        }
        _assertEmpty(258);
        _assertEmpty(type(uint256).max - 1);
    }

    function test_suppliedLeafIsNotBoundToCallerOrIndex() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        vm.warp(UNLOCK);
        vm.prank(alice);
        vault.claim(0, ROOT, _proof());
        vm.prank(bob);
        vault.claim(1, ROOT, _proof());
        _assertRecord(0, alice, UNLOCK);
        _assertRecord(1, bob, UNLOCK);
    }

    function test_claimPaysNoAssetsAndChargesNoFee() public {
        vm.deal(address(vault), 2 ether);
        vm.warp(UNLOCK);
        uint256 callerBalance = address(this).balance;
        vault.claim(6, ROOT, _proof());
        assertEq(address(vault).balance, 2 ether);
        assertEq(address(this).balance, callerBalance);
        assertEq(vault.totalSupply(), 0);
    }

    function test_claimIsNonpayable() public {
        vm.warp(UNLOCK);
        vm.deal(address(this), 1 ether);
        (bool success,) = address(vault).call{value: 1 wei}(abi.encodeCall(vault.claim, (6, ROOT, _proof())));
        assertFalse(success);
        _assertEmpty(6);
        assertEq(address(vault).balance, 0);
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
        vault.claim(6, ROOT, _proof());
        vm.warp(EXPIRY);
        vm.startPrank(OWNER);
        vault.sweepAfterExpiry(payable(recipient));
        vm.deal(address(vault), 1 ether);
        vault.sweepAfterExpiry(payable(recipient));
        vm.stopPrank();
        assertEq(recipient.balance, 1 ether);
        _assertRecord(6, address(this), UNLOCK);
    }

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

    function testFuzz_claimInWindow(uint256 index, address claimant, uint256 timestamp) public {
        vm.assume(claimant != address(0));
        timestamp = bound(timestamp, UNLOCK, EXPIRY - 1);
        vm.warp(timestamp);
        vm.prank(claimant);
        vault.claim(index, ROOT, _proof());
        _assertRecord(index, claimant, timestamp);
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        vault.claim(index, ROOT, _proof());
        _assertRecord(index, claimant, timestamp);
    }

    function testFuzz_distinctIndicesDoNotAlias(uint256 first, uint256 second) public {
        vm.assume(first != second);
        vm.warp(UNLOCK);
        vault.claim(first, ROOT, _proof());
        _assertEmpty(second);
        vault.claim(second, ROOT, _proof());
        _assertRecord(first, address(this), UNLOCK);
        _assertRecord(second, address(this), UNLOCK);
    }

    function testFuzz_beforeUnlockAlwaysReverts(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, 0, UNLOCK - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        vault.claim(index, ROOT, _proof());
        _assertEmpty(index);
    }

    function testFuzz_afterExpiryAlwaysReverts(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, EXPIRY, type(uint256).max);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        vault.claim(index, ROOT, _proof());
        _assertEmpty(index);
    }

    function testFuzz_invalidEmptyProofDoesNotConsumeIndex(bytes32 leaf, uint256 index) public {
        vm.assume(leaf != ROOT);
        vm.warp(UNLOCK);
        assertFalse(vault.verifyLeaf(leaf, _proof()));
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(index, leaf, _proof());
        _assertEmpty(index);
    }

    function testFuzz_verifyMatchesOpenZeppelin(bytes32 leaf, bytes32[] memory proof) public view {
        assertEq(vault.verifyLeaf(leaf, proof), MerkleProof.verify(proof, ROOT, leaf));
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
