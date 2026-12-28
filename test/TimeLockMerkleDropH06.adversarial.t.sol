// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH06} from "../src/TimeLockMerkleDropH06.sol";
import {KnownTree} from "./utils/KnownTree.sol";
import {WalletGas} from "./utils/WalletGas.sol";

/// @dev Uses storage on receipt, so it needs far more than a 2300-gas stipend.
contract BookkeepingRecipient {
    uint256 public received;
    uint256 public payments;

    event Booked(uint256 amount);

    receive() external payable {
        received += msg.value;
        ++payments;
        emit Booked(msg.value);
    }
}

/// @dev Burns every unit of gas it is forwarded.
contract GasBurner {
    receive() external payable {
        assembly ("memory-safe") {
            invalid()
        }
    }
}

/// @dev Not the owner: tries every way back into the vault while it is being paid.
contract NestedCaller {
    TimeLockMerkleDropH06 private immutable _vault;
    bytes4 public sweepRejection;
    bytes4 public claimRejection;

    constructor(TimeLockMerkleDropH06 vault) {
        _vault = vault;
    }

    receive() external payable {
        try _vault.sweepAfterExpiry(payable(address(this))) {}
        catch (bytes memory reason) {
            sweepRejection = bytes4(reason);
        }
        try _vault.claim(0, _vault.MERKLE_ROOT(), new bytes32[](0)) {}
        catch (bytes memory reason) {
            claimRejection = bytes4(reason);
        }
    }
}

/// @dev Sends part of what it is paid straight back.
contract Refunder {
    uint256 private immutable _refund;

    constructor(uint256 refund) {
        _refund = refund;
    }

    receive() external payable {
        (bool ok,) = msg.sender.call{value: _refund}("");
        require(ok, "refund refused");
    }
}

/// @notice Edges the first suite leaves open: real multi-leaf proofs, storage packing, malformed calls,
///         hostile sweep recipients and the gas a wallet sends.
contract TimeLockMerkleDropH06AdversarialTest is WalletGas, KnownTree {
    TimeLockMerkleDropH06 private vault;

    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 private constant UNLOCK = 1_798_671_600;
    uint256 private constant EXPIRY = 1_798_758_000;
    bytes32 private constant ROOT = 0x1f4833418ccffecb04d8b2f5f5dece51f13f848687350ad21388c673362c11bb;

    function setUp() public {
        vault = new TimeLockMerkleDropH06();
    }

    function _none() private pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _assertUnclaimed(TimeLockMerkleDropH06 target, uint256 index) private view {
        assertFalse(target.isClaimed(index), "index consumed");
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    // ------------------------------------------------------------------ real tree

    function test_everyMemberOfARealTreeClaimsWithItsOwnProof() public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        for (uint256 i; i < LEAVES; ++i) {
            address claimant = address(uint160(0x1000 + i));
            uint256 at = i % 2 == 0 ? UNLOCK : EXPIRY - 1;
            vm.warp(at);
            assertTrue(real.verifyLeaf(_leaf(i), proofs[i]));
            vm.prank(claimant);
            real.claim(i, _leaf(i), proofs[i]);
            (address who, bytes32 leaf, uint64 when) = real.claimRecord(i);
            assertEq(who, claimant);
            assertEq(leaf, _leaf(i));
            assertEq(when, at);
        }
        vm.expectRevert(TimeLockMerkleDropH06.AlreadyClaimed.selector);
        real.claim(0, _leaf(0), proofs[0]);
        // The production root is not a member of this tree.
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        real.claim(99, ROOT, _none());
    }

    function test_aRealProofIsRefusedOutsideTheWindow() public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        real.claim(0, _leaf(0), proofs[0]);
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        real.claim(0, _leaf(0), proofs[0]);
        _assertUnclaimed(real, 0);
    }

    function test_truncatedExtendedAndSwappedProofsAreRefused() public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        vm.warp(UNLOCK);
        for (uint256 i; i < LEAVES; ++i) {
            bytes32[] memory right = proofs[i];
            bytes32[] memory short = new bytes32[](right.length - 1);
            bytes32[] memory long = new bytes32[](right.length + 1);
            for (uint256 j; j < right.length; ++j) {
                if (j < short.length) short[j] = right[j];
                long[j] = right[j];
            }
            _refuse(real, i, _leaf(i), short);
            _refuse(real, i, _leaf(i), long);
            _refuse(real, i, _leaf(i), _none());
            _refuse(real, i, _leaf(i), proofs[(i + 1) % LEAVES]);
            _refuse(real, i, _leaf(LEAVES + i), right);
        }
    }

    function _refuse(TimeLockMerkleDropH06 target, uint256 index, bytes32 leaf, bytes32[] memory proof) private {
        assertFalse(target.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        target.claim(index, leaf, proof);
        _assertUnclaimed(target, index);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_oneFlippedBitBreaksARealProof(uint256 member, uint256 word, uint8 bit) public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        member = bound(member, 0, LEAVES - 1);
        bytes32[] memory proof = proofs[member];
        bytes32 leaf = _leaf(member);
        word = bound(word, 0, proof.length); // the last value flips the leaf instead
        bytes32 flip = bytes32(uint256(1) << bit);
        if (word == proof.length) leaf ^= flip;
        else proof[word] ^= flip;
        vm.warp(UNLOCK);
        _refuse(real, member, leaf, proof);
    }

    /// @dev No non-empty proof of the production root is known, so any that passes is a break.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_madeUpProofsNeverClaim(uint256 index, bytes32 leaf, bytes32[] memory proof, bytes32 first)
        public
    {
        if (proof.length == 0) {
            proof = new bytes32[](1);
            proof[0] = first;
        }
        vm.warp(UNLOCK);
        _refuse(vault, index, leaf, proof);
        _refuse(vault, index, ROOT, proof);
    }

    // ------------------------------------------------------------------ constants, storage and log layout

    function test_boundsAreTheCalendarInstantsOfTheBrief() public view {
        // 1970-01-01 to 2026-01-01 is 56 years with 14 leap days; December 30 is day index 363.
        uint256 dec30 = (56 * 365 + 14 + 363) * 1 days;
        assertEq(vault.UNLOCK_AT(), dec30 + 23 hours);
        assertEq(vault.EXPIRES_AT(), dec30 + 1 days + 23 hours);
    }

    function _claimWrites(TimeLockMerkleDropH06 target, uint256 index, bytes32[] memory proof)
        private
        returns (bytes32[] memory writes)
    {
        vm.record();
        target.claim(index, _leaf(4), proof);
        (, writes) = vm.accesses(address(target));
    }

    function _shared(bytes32[] memory a, bytes32[] memory b) private pure returns (uint256 count, bytes32 slot) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) {
                    ++count;
                    slot = a[i];
                }
            }
        }
    }

    function test_claimedFlagsArePackedTwoHundredFiftySixToASlot() public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        vm.warp(UNLOCK);
        bytes32[] memory low = _claimWrites(real, 0, proofs[4]);
        bytes32[] memory high = _claimWrites(real, 255, proofs[4]);
        bytes32[] memory next = _claimWrites(real, 256, proofs[4]);
        (uint256 count, bytes32 word) = _shared(low, high);
        assertEq(count, 1, "indices 0 and 255 share one word");
        assertEq(uint256(vm.load(address(real), word)), 1 | (uint256(1) << 255));
        (count,) = _shared(low, next);
        assertEq(count, 0, "index 256 starts another word");
        (count,) = _shared(high, next);
        assertEq(count, 0);
    }

    /// @dev Each pair agrees in everything but one part of the index, so a mask or word number that
    ///      drops that part makes the first claim consume the second index as well.
    function test_indicesThatDifferInOnePartOnlyDoNotAlias() public {
        uint256[2][8] memory pairs = [
            [uint256(0), 128], // a 7-bit mask
            [uint256(127), 255],
            [uint256(3), 3 + 256], // the lowest bit of the word number
            [uint256(5), 5 + (uint256(1) << 64)], // an index cut to 64, 128, 160 or 255 bits
            [uint256(5), 5 + (uint256(1) << 128)],
            [uint256(5), 5 + (uint256(1) << 160)],
            [uint256(5), 5 + (uint256(1) << 255)],
            [type(uint256).max, type(uint128).max]
        ];
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        vm.warp(UNLOCK);
        for (uint256 i; i < pairs.length; ++i) {
            for (uint256 first; first < 2; ++first) {
                TimeLockMerkleDropH06 real = _vaultWithRoot(root);
                (uint256 a, uint256 b) = (pairs[i][first], pairs[i][1 - first]);
                real.claim(a, _leaf(0), proofs[0]);
                assertTrue(real.isClaimed(a));
                _assertUnclaimed(real, b);
                vm.prank(OWNER);
                real.claim(b, _leaf(4), proofs[4]);
                (address who, bytes32 leaf,) = real.claimRecord(a);
                assertEq(who, address(this));
                assertEq(leaf, _leaf(0));
                (who, leaf,) = real.claimRecord(b);
                assertEq(who, OWNER);
                assertEq(leaf, _leaf(4));
            }
        }
    }

    function test_claimLogHasTheAgreedSignatureAndLayout() public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        address claimant = makeAddr("claimant");
        vm.warp(UNLOCK + 6);
        vm.recordLogs();
        vm.prank(claimant);
        real.claim(type(uint256).max, _leaf(0), proofs[0]);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(real));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(uint256(logs[0].topics[1]), 6);
        assertEq(uint256(logs[0].topics[2]), type(uint256).max);
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(claimant))));
        assertEq(logs[0].data, abi.encode(_leaf(0), uint64(UNLOCK + 6)));
    }

    // ------------------------------------------------------------------ surface and malformed calls

    function test_constructorRefusesEth() public {
        bytes memory code = type(TimeLockMerkleDropH06).creationCode;
        vm.deal(address(this), 1 ether);
        address paid;
        address free;
        assembly ("memory-safe") {
            paid := create(1, add(code, 32), mload(code))
            free := create(0, add(code, 32), mload(code))
        }
        assertEq(paid, address(0));
        assertTrue(free != address(0));
    }

    function test_noTokenPauseUpgradeOrOwnershipEntryPoints() public {
        bytes[18] memory calls = [
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("unpause()"),
            abi.encodeWithSignature("mint(address,uint256)", OWNER, 1),
            abi.encodeWithSignature("transfer(address,uint256)", OWNER, 0),
            abi.encodeWithSignature("transferFrom(address,address,uint256)", OWNER, OWNER, 0),
            abi.encodeWithSignature("approve(address,uint256)", OWNER, 1),
            abi.encodeWithSignature("balanceOf(address)", OWNER),
            abi.encodeWithSignature("initialize()"),
            abi.encodeWithSignature("upgradeTo(address)", OWNER),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", OWNER, ""),
            abi.encodeWithSignature("transferOwnership(address)", OWNER),
            abi.encodeWithSignature("renounceOwnership()"),
            abi.encodeWithSignature("setMerkleRoot(bytes32)", ROOT),
            abi.encodeWithSignature("setUnlockAt(uint256)", 0),
            abi.encodeWithSignature("withdraw()"),
            abi.encodeWithSignature("sweep(address)", OWNER),
            abi.encodeWithSignature("execute(address,uint256,bytes)", OWNER, 1, ""),
            abi.encodeWithSignature("multicall(bytes[])", new bytes[](0))
        ];
        vm.deal(address(vault), 1 ether);
        uint256[3] memory times = [UNLOCK - 1, UNLOCK, EXPIRY];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < calls.length; ++i) {
                vm.prank(OWNER);
                (bool ok,) = address(vault).call(calls[i]);
                assertFalse(ok);
            }
        }
        assertEq(address(vault).balance, 1 ether);
    }

    /// @dev There is no fallback: calldata that names no function reverts and keeps none of the ETH sent.
    function testFuzz_unknownCalldataReverts(bytes4 selector, bytes memory tail, uint96 value) public {
        bytes4[13] memory known = [
            vault.DROP_HOUR.selector,
            vault.UNLOCK_AT.selector,
            vault.EXPIRES_AT.selector,
            vault.MERKLE_ROOT.selector,
            vault.owner.selector,
            vault.symbol.selector,
            vault.totalSupply.selector,
            vault.isWindowOpen.selector,
            vault.isClaimed.selector,
            vault.claimRecord.selector,
            vault.verifyLeaf.selector,
            vault.claim.selector,
            vault.sweepAfterExpiry.selector
        ];
        for (uint256 i; i < known.length; ++i) {
            if (selector == known[i]) selector = 0xffffffff;
        }
        vm.deal(OWNER, value);
        vm.prank(OWNER);
        (bool ok,) = address(vault).call{value: value}(bytes.concat(selector, tail));
        assertFalse(ok);
        assertEq(address(vault).balance, 0);
        assertEq(OWNER.balance, value);
    }

    function test_calldataTooShortForASelectorReverts() public {
        for (uint256 length = 1; length < 4; ++length) {
            (bool ok,) = address(vault).call(new bytes(length));
            assertFalse(ok);
        }
    }

    function test_malformedClaimCalldataConsumesNothing() public {
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        bytes32 leaf = _leaf(4);
        bytes32[] memory proof = proofs[4]; // two elements
        vm.warp(UNLOCK);
        bytes4 selector = real.claim.selector;
        uint256 at = 0x60;
        bytes[4] memory calls = [
            abi.encodePacked(selector),
            abi.encodeWithSelector(selector, uint256(6), leaf), // proof missing
            abi.encodeWithSelector(selector, uint256(6), leaf, at, uint256(2), proof[0]), // second element missing
            abi.encodeWithSelector(selector, uint256(6), leaf, at, type(uint256).max, proof[0], proof[1])
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory reason) = address(real).call(calls[i]);
            assertFalse(ok);
            assertEq(reason.length, 0, "refused by the decoder, not by a named error");
        }
        _assertUnclaimed(real, 6);
        // The same call well formed goes through, so the refusals above are about the encoding.
        (bool good,) =
            address(real).call(abi.encodeWithSelector(selector, uint256(6), leaf, at, uint256(2), proof[0], proof[1]));
        assertTrue(good);
        assertTrue(real.isClaimed(6));
    }

    function test_ownerHasNoClaimPrivilege() public {
        vm.startPrank(OWNER);
        vm.warp(UNLOCK - 1);
        vm.expectRevert(TimeLockMerkleDropH06.NotYetUnlocked.selector);
        vault.claim(0, ROOT, _none());
        vm.warp(UNLOCK);
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(0, bytes32(uint256(1)), _none());
        vm.expectRevert(TimeLockMerkleDropH06.InvalidProof.selector);
        vault.claim(0, ROOT, _none());
        vm.warp(EXPIRY);
        vm.expectRevert(TimeLockMerkleDropH06.DropExpired.selector);
        vault.claim(0, ROOT, _none());
        vm.stopPrank();
        _assertUnclaimed(vault, 0);
    }

    // ------------------------------------------------------------------ sweep

    function test_sweepRefusesEthAndDirtyRecipients() public {
        vm.warp(EXPIRY);
        vm.deal(address(vault), 1 ether);
        vm.deal(OWNER, 1 ether);
        vm.startPrank(OWNER);
        (bool ok,) = address(vault).call{value: 1}(abi.encodeCall(vault.sweepAfterExpiry, (payable(OWNER))));
        assertFalse(ok, "sweep is nonpayable");
        (ok,) = address(vault)
            .call(
                abi.encodeWithSelector(vault.sweepAfterExpiry.selector, uint256(uint160(OWNER)) | (uint256(1) << 160))
            );
        assertFalse(ok, "address with high bits set");
        vm.stopPrank();
        assertEq(address(vault).balance, 1 ether);
    }

    function test_strangerIsRefusedBeforeAndAfterExpiry() public {
        address stranger = makeAddr("stranger");
        vm.deal(address(vault), 1 ether);
        uint256[4] memory times = [uint256(0), UNLOCK, EXPIRY - 1, EXPIRY];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.prank(stranger, OWNER); // tx.origin is the owner, the caller is not
            vm.expectRevert(TimeLockMerkleDropH06.Unauthorized.selector);
            vault.sweepAfterExpiry(payable(stranger));
        }
        assertEq(address(vault).balance, 1 ether);
    }

    function test_recipientThatBurnsItsGasFailsTheSweepNamed() public {
        GasBurner burner = new GasBurner();
        vm.deal(address(vault), 1 ether);
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH06.SweepFailed.selector);
        vault.sweepAfterExpiry{gas: 2_000_000}(payable(address(burner)));
        assertEq(address(vault).balance, 1 ether);
        // The failed attempt does not leave the guard locked.
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(OWNER));
        assertEq(address(vault).balance, 0);
    }

    function test_recipientCannotReenterSweepOrClaim() public {
        NestedCaller nested = new NestedCaller(vault);
        vm.deal(address(vault), 1 ether);
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(address(nested)));
        assertEq(nested.sweepRejection(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(nested.claimRejection(), TimeLockMerkleDropH06.DropExpired.selector);
        assertEq(address(nested).balance, 1 ether);
        _assertUnclaimed(vault, 0);
    }

    function testFuzz_ethReturnedDuringASweepStaysSweepable(uint96 amount, uint96 refund) public {
        refund = uint96(bound(refund, 0, amount));
        Refunder refunder = new Refunder(refund);
        vm.deal(address(vault), amount);
        vm.warp(EXPIRY);
        vm.startPrank(OWNER);
        vault.sweepAfterExpiry(payable(address(refunder)));
        assertEq(address(vault).balance, refund);
        address last = makeAddr("last");
        vault.sweepAfterExpiry(payable(last));
        vm.stopPrank();
        assertEq(address(vault).balance, 0);
        assertEq(last.balance, refund);
        assertEq(address(refunder).balance, amount - refund);
    }

    function test_theLargestBalanceSweepsWhole() public {
        address recipient = makeAddr("recipient");
        vm.deal(address(vault), type(uint128).max);
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        vault.sweepAfterExpiry(payable(recipient));
        assertEq(recipient.balance, type(uint128).max);
        assertEq(address(vault).balance, 0);
    }

    // ------------------------------------------------------------------ a wallet's gas

    /// @dev `sweepAfterExpiry` catches a failed call, so it is the function this check is for.
    function test_walletGas_sweep() public {
        BookkeepingRecipient bookkeeper = new BookkeepingRecipient();
        vm.deal(address(vault), 1 ether);
        vm.warp(EXPIRY);
        address[3] memory recipients = [makeAddr("fresh account"), OWNER, address(bookkeeper)];
        for (uint256 i; i < recipients.length; ++i) {
            assertSameAtWalletGas(
                OWNER, address(vault), abi.encodeCall(vault.sweepAfterExpiry, (payable(recipients[i])))
            );
        }
        assertEq(address(vault).balance, 1 ether, "the check leaves state alone");
    }

    function test_walletGas_claimAndDonation() public {
        address wallet = makeAddr("wallet");
        vm.warp(UNLOCK);
        (bytes32 root, bytes32[][] memory proofs) = _tree();
        TimeLockMerkleDropH06 real = _vaultWithRoot(root);
        assertSameAtWalletGas(wallet, address(real), abi.encodeCall(real.claim, (0, _leaf(0), proofs[0])));
        assertSameAtWalletGas(wallet, address(real), abi.encodeCall(real.claim, (6, _leaf(4), proofs[4])));
        vm.deal(wallet, 1 ether);
        assertSameAtWalletGas(wallet, address(vault), 1 ether, "");
    }

    /// @dev Whatever gas the owner sends, a sweep that returns has paid the recipient in full.
    function testFuzz_sweepNeverSucceedsUnpaid(uint256 gasLimit) public {
        BookkeepingRecipient bookkeeper = new BookkeepingRecipient();
        gasLimit = bound(gasLimit, 0, 200_000);
        vm.deal(address(vault), 1 ether);
        vm.warp(EXPIRY);
        vm.prank(OWNER);
        (bool ok,) =
            address(vault).call{gas: gasLimit}(abi.encodeCall(vault.sweepAfterExpiry, (payable(address(bookkeeper)))));
        assertEq(bookkeeper.received(), ok ? 1 ether : 0);
        assertEq(bookkeeper.payments(), ok ? 1 : 0);
        assertEq(address(vault).balance, ok ? 0 : 1 ether);
    }
}
