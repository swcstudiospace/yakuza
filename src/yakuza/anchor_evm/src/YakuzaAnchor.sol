// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {AnchorList} from "./AnchorList.sol";
import {IZKBridge} from "./IZKBridge.sol";

/// @notice The anchors, or the statements, of one writer on EXPchain, each of which it can have zkBridge copy to a
/// `YakuzaWitness` on another chain. There is no owner, no upgrade and no way to take a line out.
/// @dev The settings are in storage, not immutables, so that the deployed code of every instance is
/// the code that the source builds to. Nothing changes them after the constructor.
contract YakuzaAnchor is AnchorList {
    /// @notice The only account that may add a line or have one copied.
    address public writer;
    /// @notice The zkBridge contract on this chain.
    IZKBridge public bridge;

    error NotTheWriter();
    error NotHeld();
    error BadSetting();

    constructor(address writer_, IZKBridge bridge_, bool statements_) AnchorList(statements_) {
        if (writer_ == address(0) || address(bridge_).code.length == 0) revert BadSetting();
        writer = writer_;
        bridge = bridge_;
    }

    modifier onlyWriter() {
        _onlyWriter();
        _;
    }

    /// @notice Adds a line.
    function anchor(string calldata line) external onlyWriter {
        add(line);
    }

    /// @notice Sends a line that is held to `witness` on the zkBridge chain `dstChainId`. The value
    /// sent with the call is zkBridge's fee and goes to it whole.
    function relay(string calldata line, uint16 dstChainId, address witness)
        external
        payable
        onlyWriter
        returns (uint64 nonce)
    {
        if (!holds(line)) revert NotHeld();
        return bridge.send{value: msg.value}(dstChainId, witness, bytes(line));
    }

    function _onlyWriter() private view {
        if (msg.sender != writer) revert NotTheWriter();
    }
}
