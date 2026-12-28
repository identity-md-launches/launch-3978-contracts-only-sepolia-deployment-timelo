// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH06} from "../src/TimeLockMerkleDropH06.sol";
import {KnownTree} from "./utils/KnownTree.sol";

contract RefusingRecipient {
    receive() external payable {
        revert("no");
    }
}

/// @dev Puts ETH in the vault without running its code.
contract ForcedEth {
    constructor(address target) payable {
        selfdestruct(payable(target));
    }
}

/// @notice Drives the vault with several callers over a clock that only moves forward. Each call's result
///         is compared with the brief's rules; a difference is kept in `mismatches`, which an invariant
///         reads, because a revert inside a handler is not by itself a failure.
contract VaultHandler is KnownTree {
    TimeLockMerkleDropH06 public immutable vault;
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint256 public constant UNLOCK = 1_798_671_600;
    uint256 public constant EXPIRY = 1_798_758_000;
    bytes32 public immutable root;
    uint256 public constant START_BALANCE = 1_000 ether;

    struct Ghost {
        bool claimed;
        address claimant;
        uint256 at;
        bytes32 leaf;
    }

    uint256[13] private _indices = [
        uint256(0), 1, 6, 254, 255, 256, 257, 127, 512, uint256(1) << 128, type(uint256).max - 1, type(uint256).max, 128
    ];
    bytes32[][] private _proofs;
    mapping(uint256 index => Ghost ghost) public ghosts;
    mapping(address actor => uint256 amount) public donatedBy;
    address[4] public actors;
    address[2] public recipients;
    address public immutable refusing;

    uint256 public clock;
    uint256 public deposited;
    uint256 public swept;
    uint256 public sweptBeforeExpiry;
    uint256 public mismatches;
    string public firstMismatch;

    uint256 public goodClaims;
    uint256 public earlyClaims;
    uint256 public lateClaims;
    uint256 public duplicateClaims;
    uint256 public badProofs;
    uint256 public goodSweeps;
    uint256 public refusedSweeps;

    constructor(TimeLockMerkleDropH06 vault_) {
        vault = vault_;
        bytes32[][] memory proofs;
        (root, proofs) = _tree();
        for (uint256 i; i < proofs.length; ++i) {
            _proofs.push(proofs[i]);
        }
        refusing = address(new RefusingRecipient());
        clock = UNLOCK - 3 hours;
        for (uint256 i; i < actors.length; ++i) {
            actors[i] = address(uint160(0xA11CE000 + i));
            vm.deal(actors[i], START_BALANCE);
        }
        recipients = [address(0xCAFE0001), address(0xCAFE0002)];
    }

    function indexCount() external view returns (uint256) {
        return _indices.length;
    }

    function indexAt(uint256 i) external view returns (uint256) {
        return _indices[i];
    }

    function _check(bool right, string memory what) private {
        if (right) return;
        if (mismatches++ == 0) firstMismatch = what;
    }

    function _sameResult(bool ok, bytes memory data, bytes4 expected) private pure returns (bool) {
        if (expected == bytes4(0)) return ok && data.length == 0;
        return !ok && data.length == 4 && bytes4(data) == expected;
    }

    // ---- clock

    function wait_(uint256 step) external {
        clock += bound(step, 1, 2 hours);
    }

    function waitForNextBoundary() external {
        uint256[4] memory edges = [UNLOCK - 1, UNLOCK, EXPIRY - 1, EXPIRY];
        for (uint256 i; i < edges.length; ++i) {
            if (clock < edges[i]) {
                clock = edges[i];
                return;
            }
        }
    }

    // ---- claims

    function claim(uint256 actorSeed, uint256 indexSeed, uint256 memberSeed) external {
        uint256 member = memberSeed % LEAVES;
        _claim(actors[actorSeed % actors.length], _index(indexSeed), _leaf(member), _proofs[member], true);
    }

    /// @dev Five kinds of refused proof: a made-up leaf alone, the public root alone, the root under a
    ///      made-up sibling, a member with another member's proof, and a member with one bit changed.
    function claimWithBadProof(uint256 actorSeed, uint256 indexSeed, uint256 memberSeed, uint256 kind, bytes32 junk)
        external
    {
        uint256 member = memberSeed % LEAVES;
        kind %= 5;
        bytes32 leaf = _leaf(member);
        bytes32[] memory proof;
        if (kind == 0) {
            leaf = junk;
        } else if (kind == 1) {
            leaf = root;
        } else if (kind == 2) {
            leaf = root;
            proof = new bytes32[](1);
            proof[0] = junk;
        } else if (kind == 3) {
            proof = _proofs[(member + 1) % LEAVES];
        } else {
            leaf ^= bytes32(uint256(1) << uint8(uint256(junk)));
            proof = _proofs[member];
        }
        _claim(actors[actorSeed % actors.length], _index(indexSeed), leaf, proof, false);
    }

    function _index(uint256 seed) private view returns (uint256) {
        return _indices[seed % _indices.length];
    }

    function _claim(address actor, uint256 index, bytes32 leaf, bytes32[] memory proof, bool provable) private {
        Ghost storage ghost = ghosts[index];
        bytes4 expected;
        if (clock < UNLOCK) {
            expected = TimeLockMerkleDropH06.NotYetUnlocked.selector;
            ++earlyClaims;
        } else if (clock >= EXPIRY) {
            expected = TimeLockMerkleDropH06.DropExpired.selector;
            ++lateClaims;
        } else if (ghost.claimed) {
            expected = TimeLockMerkleDropH06.AlreadyClaimed.selector;
            ++duplicateClaims;
        } else if (!provable) {
            expected = TimeLockMerkleDropH06.InvalidProof.selector;
            ++badProofs;
        }
        vm.warp(clock);
        vm.prank(actor);
        (bool ok, bytes memory data) = address(vault).call(abi.encodeCall(vault.claim, (index, leaf, proof)));
        _check(_sameResult(ok, data, expected), "claim result");
        // What the vault did, not what it should have done, is what the record invariant must see.
        if (ok && !ghost.claimed) {
            ghosts[index] = Ghost(true, actor, clock, leaf);
            ++goodClaims;
        }
    }

    // ---- value

    function donate(uint256 actorSeed, uint256 amount) external {
        address actor = actors[actorSeed % actors.length];
        amount = bound(amount, 0, actor.balance / 4);
        vm.warp(clock);
        vm.prank(actor);
        (bool ok,) = address(vault).call{value: amount}("");
        _check(ok, "donation refused");
        if (!ok) return;
        deposited += amount;
        donatedBy[actor] += amount;
    }

    function forceEth(uint256 amount) external {
        amount = bound(amount, 0, 5 ether);
        vm.deal(address(this), amount);
        new ForcedEth{value: amount}(address(vault));
        deposited += amount;
    }

    function claimWithEth(uint256 actorSeed, uint256 indexSeed) external {
        address actor = actors[actorSeed % actors.length];
        uint256 index = _index(indexSeed);
        if (actor.balance == 0) return;
        vm.warp(clock);
        vm.prank(actor);
        (bool ok,) = address(vault).call{value: 1}(abi.encodeCall(vault.claim, (index, _leaf(0), _proofs[0])));
        _check(!ok, "claim took ETH");
    }

    function sweepAsOwner(uint256 toSeed) external {
        address[5] memory to = [recipients[0], recipients[1], refusing, address(0), address(vault)];
        _sweep(OWNER, to[toSeed % to.length]);
    }

    function sweepAsStranger(uint256 actorSeed, uint256 toSeed) external {
        address actor = actors[actorSeed % actors.length];
        _sweep(actor, toSeed % 2 == 0 ? actor : recipients[0]);
    }

    function _sweep(address caller, address to) private {
        bytes4 expected;
        if (caller != OWNER) expected = TimeLockMerkleDropH06.Unauthorized.selector;
        else if (clock < EXPIRY) expected = TimeLockMerkleDropH06.NotYetExpired.selector;
        else if (to == address(0) || to == address(vault)) expected = TimeLockMerkleDropH06.InvalidRecipient.selector;
        else if (to == refusing) expected = TimeLockMerkleDropH06.SweepFailed.selector;

        uint256 vaultBefore = address(vault).balance;
        uint256 toBefore = to.balance;
        vm.warp(clock);
        vm.prank(caller);
        (bool ok, bytes memory data) = address(vault).call(abi.encodeCall(vault.sweepAfterExpiry, (payable(to))));
        _check(_sameResult(ok, data, expected), "sweep result");
        if (!ok) {
            ++refusedSweeps;
            _check(address(vault).balance == vaultBefore, "refused sweep moved ETH");
            return;
        }
        ++goodSweeps;
        swept += vaultBefore;
        if (clock < EXPIRY) sweptBeforeExpiry += vaultBefore;
        _check(address(vault).balance == 0, "sweep left ETH behind");
        _check(to.balance == toBefore + vaultBefore, "recipient short");
    }
}

/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH06InvariantTest is KnownTree {
    TimeLockMerkleDropH06 private vault;
    VaultHandler private handler;

    function setUp() public {
        // No member of the production tree is known, so the vault carries the root of one that is.
        (bytes32 root,) = _tree();
        vault = _vaultWithRoot(root);
        handler = new VaultHandler(vault);
        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = handler.wait_.selector;
        selectors[1] = handler.waitForNextBoundary.selector;
        selectors[2] = handler.claim.selector;
        selectors[3] = handler.claimWithBadProof.selector;
        selectors[4] = handler.donate.selector;
        selectors[5] = handler.forceEth.selector;
        selectors[6] = handler.claimWithEth.selector;
        selectors[7] = handler.sweepAsOwner.selector;
        selectors[8] = handler.sweepAsStranger.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function _assertEveryCallFollowedTheRules() private view {
        assertEq(handler.mismatches(), 0, handler.firstMismatch());
    }

    /// @notice Every claim and sweep succeeded, or reverted with the named error, as the brief says.
    function invariant_everyCallFollowsTheRules() public view {
        _assertEveryCallFollowedTheRules();
    }

    /// @notice The vault holds exactly what came in less what the owner swept, and the sweeps arrived.
    function invariant_ethIsConserved() public view {
        assertEq(address(vault).balance, handler.deposited() - handler.swept());
        assertEq(handler.recipients(0).balance + handler.recipients(1).balance, handler.swept());
        assertEq(handler.refusing().balance, 0);
    }

    /// @notice Nothing leaves before expiry.
    function invariant_nothingLeavesBeforeExpiry() public view {
        assertEq(handler.sweptBeforeExpiry(), 0);
        if (handler.clock() < handler.EXPIRY()) assertEq(address(vault).balance, handler.deposited());
    }

    /// @notice Callers pay only what they chose to donate and are never paid.
    function invariant_callersPayNoFeeAndReceiveNothing() public view {
        for (uint256 i; i < 4; ++i) {
            address actor = handler.actors(i);
            assertEq(actor.balance, handler.START_BALANCE() - handler.donatedBy(actor));
        }
    }

    /// @notice An index is claimed exactly when a claim on it succeeded, and keeps its first record.
    function invariant_recordsAreWrittenOnceAndKept() public view {
        uint256 claimed;
        for (uint256 i; i < handler.indexCount(); ++i) {
            uint256 index = handler.indexAt(i);
            (bool expected, address expectedClaimant, uint256 at, bytes32 expectedLeaf) = handler.ghosts(index);
            (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
            assertEq(vault.isClaimed(index), expected);
            assertEq(claimant, expectedClaimant);
            assertEq(leaf, expectedLeaf);
            assertEq(claimedAt, at);
            if (!expected) continue;
            ++claimed;
            assertGe(claimedAt, handler.UNLOCK());
            assertLt(claimedAt, handler.EXPIRY());
        }
        assertEq(claimed, handler.goodClaims());
        // Neighbours no handler call ever claims.
        assertFalse(vault.isClaimed(2));
        assertFalse(vault.isClaimed(253));
        assertFalse(vault.isClaimed(258));
        assertFalse(vault.isClaimed(type(uint256).max - 2));
    }

    /// @notice The window follows the clock and never reopens; the constants and the owner never move.
    function invariant_windowAndConstantsHold() public {
        uint256 clock = handler.clock();
        vm.warp(clock);
        assertEq(vault.isWindowOpen(), clock >= handler.UNLOCK() && clock < handler.EXPIRY());
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.symbol(), "TLMD06");
        assertEq(vault.owner(), handler.OWNER());
        assertEq(vault.MERKLE_ROOT(), handler.root());
        assertEq(vault.UNLOCK_AT(), handler.UNLOCK());
        assertEq(vault.EXPIRES_AT(), handler.EXPIRY());
    }

    /// @dev The invariants mean something only if the handler can reach every outcome. This walks it
    ///      through all of them and then holds the result to the same invariants.
    function test_handlerReachesEveryOutcome() public {
        handler.donate(0, 7 ether);
        handler.forceEth(1 ether);
        handler.waitForNextBoundary(); // UNLOCK - 1
        handler.claim(0, 0, 0);
        assertEq(handler.earlyClaims(), 1);
        handler.waitForNextBoundary(); // UNLOCK
        handler.claim(0, 0, 0);
        handler.claim(1, 0, 1);
        for (uint256 kind; kind < 5; ++kind) {
            handler.claimWithBadProof(1, 1, kind, kind, bytes32(uint256(7)));
        }
        handler.claimWithEth(1, 1);
        handler.waitForNextBoundary(); // EXPIRY - 1
        handler.claim(2, 11, 5);
        handler.sweepAsOwner(0);
        assertEq(handler.goodClaims(), 2);
        assertEq(handler.duplicateClaims(), 1);
        assertEq(handler.badProofs(), 5);
        assertEq(handler.goodSweeps(), 0);
        handler.waitForNextBoundary(); // EXPIRY
        assertEq(handler.clock(), handler.EXPIRY());
        handler.claim(3, 3, 3);
        assertEq(handler.lateClaims(), 1);
        handler.sweepAsStranger(0, 0);
        for (uint256 i = 2; i < 5; ++i) {
            handler.sweepAsOwner(i);
        }
        assertEq(handler.refusedSweeps(), 5);
        assertEq(address(vault).balance, 8 ether);
        handler.sweepAsOwner(0);
        handler.donate(1, 1 ether);
        handler.sweepAsOwner(1);
        assertEq(handler.goodSweeps(), 2);
        assertEq(handler.swept(), 9 ether);

        _assertEveryCallFollowedTheRules();
        invariant_ethIsConserved();
        invariant_nothingLeavesBeforeExpiry();
        invariant_callersPayNoFeeAndReceiveNothing();
        invariant_recordsAreWrittenOnceAndKept();
        invariant_windowAndConstantsHold();
    }
}
