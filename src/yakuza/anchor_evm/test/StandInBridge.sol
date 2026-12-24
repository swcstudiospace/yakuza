// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {IZKBridge, IZKBridgeReceiver} from "../src/IZKBridge.sol";

/// @notice Takes zkBridge's place on a local chain. It records what is sent, and whoever runs the
/// test delivers it on the other chain, as zkBridge's relayer would. It proves nothing.
contract StandInBridge is IZKBridge {
    uint256 public constant FEE = 0.001 ether;
    uint64 private nonce;

    event Sent(uint16 dstChainId, address dstAddress, address sender, bytes payload);

    function estimateFee(uint16) external pure returns (uint256) {
        return FEE;
    }

    function send(uint16 dstChainId, address dstAddress, bytes calldata payload)
        external
        payable
        returns (uint64)
    {
        require(msg.value == FEE, "not the fee");
        emit Sent(dstChainId, dstAddress, msg.sender, payload);
        return ++nonce;
    }

    function deliver(
        IZKBridgeReceiver receiver,
        uint16 srcChainId,
        address srcAddress,
        bytes calldata payload
    ) external {
        receiver.zkReceive(srcChainId, srcAddress, 1, payload);
    }
}
