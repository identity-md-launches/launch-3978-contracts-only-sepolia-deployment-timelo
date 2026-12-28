// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title Hour 06 — Quarter Turn (90°): The Hex Clock Counts in Base Six
/// @notice Non-token claim recorder for the cee.wtf Secret Santa (#simsanta) drop.
/// @dev Leaves are opaque: neither index nor msg.sender is bound into the supplied leaf.
///      The organizer's tree must have at least two leaves: `claim` refuses a zero-length proof, so the
///      public root (or a single-leaf tree whose only leaf is the root) can never be claimed.
contract TimeLockMerkleDropH06 is ReentrancyGuard {
    uint8 public constant DROP_HOUR = 6;
    uint256 public constant UNLOCK_AT = 1_798_671_600;
    uint256 public constant EXPIRES_AT = 1_798_758_000;
    bytes32 public constant MERKLE_ROOT = 0x1f4833418ccffecb04d8b2f5f5dece51f13f848687350ad21388c673362c11bb;

    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    mapping(uint256 wordIndex => uint256 bits) private _claimedBitmap;
    mapping(uint256 index => ClaimRecord record) private _records;

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error Unauthorized();
    error NotYetExpired();
    error InvalidRecipient();
    error SweepFailed();

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @dev No constructor parameters, timestamp checks, or external calls.
    constructor() {}

    /// @notice Fixed launch owner; its only privilege is the post-expiry native ETH sweep.
    function owner() public pure returns (address) {
        return OWNER;
    }

    function symbol() external pure returns (string memory) {
        return "TLMD06";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return (_claimedBitmap[index >> 8] & (uint256(1) << (index & 255))) != 0;
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Raw OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`.
    /// @dev Returns true for `(MERKLE_ROOT, [])`, the verifier's zero-length base case. `claim` is
    ///      stricter and rejects every zero-length proof, so a true result here with an empty proof
    ///      does not mean the pair is claimable.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice Records msg.sender once for the supplied index during the claim window.
    /// @dev No assets are paid out. The same leaf can be recorded at multiple unclaimed indices.
    ///      A zero-length proof reverts InvalidProof: without that check the public MERKLE_ROOT passed
    ///      as `leaf` would verify against itself and let anyone consume any index with no tree data.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        _claimedBitmap[index >> 8] |= uint256(1) << (index & 255);
        // The claim window bounds timestamp well below type(uint64).max.
        uint64 claimedAt = uint64(block.timestamp);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Sends the complete optional ETH balance to the owner's chosen recipient after expiry.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert Unauthorized();
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        (bool success,) = to.call{value: amount}("");
        if (!success) revert SweepFailed();
        emit SweptAfterExpiry(to, amount);
    }

    /// @notice Optional donations convey no claim entitlement and are sweepable only after expiry.
    receive() external payable {}
}
