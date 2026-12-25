// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {AnchorList} from "./AnchorList.sol";
import {IZKBridgeReceiver} from "./IZKBridge.sol";

/// @notice The copy of a `YakuzaAnchor`'s lines that zkBridge delivers to another chain. A line
/// gets in only from the zkBridge contract, saying that the one anchor contract sent it.
contract YakuzaWitness is AnchorList, IZKBridgeReceiver {
    /// @notice The zkBridge contract on this chain.
    address public bridge;
    /// @notice The zkBridge id of the chain that the anchor contract is on.
    uint16 public sourceChainId;
    /// @notice The anchor contract whose lines are kept.
    address public sourceAnchor;

    error NotTheBridge();
    error NotTheAnchor();
    error BadSetting();

    constructor(address bridge_, uint16 sourceChainId_, address sourceAnchor_, bool statements_)
        AnchorList(statements_)
    {
        if (bridge_.code.length == 0 || sourceChainId_ == 0 || sourceAnchor_ == address(0)) {
            revert BadSetting();
        }
        bridge = bridge_;
        sourceChainId = sourceChainId_;
        sourceAnchor = sourceAnchor_;
    }

    /// @inheritdoc IZKBridgeReceiver
    function zkReceive(uint16 srcChainId, address srcAddress, uint64, bytes calldata payload)
        external
    {
        if (msg.sender != bridge) revert NotTheBridge();
        if (srcChainId != sourceChainId || srcAddress != sourceAnchor) revert NotTheAnchor();
        add(string(payload));
    }
}
