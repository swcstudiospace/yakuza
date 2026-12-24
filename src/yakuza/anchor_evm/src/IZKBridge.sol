// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

// zkBridge's messaging interface, as https://docs.polyhedra.network/expchain/zkbridge gives it.
// Chain ids here are zkBridge's own, not the chains'.

interface IZKBridge {
    function send(uint16 dstChainId, address dstAddress, bytes calldata payload)
        external
        payable
        returns (uint64 nonce);

    function estimateFee(uint16 dstChainId) external view returns (uint256 fee);
}

interface IZKBridgeReceiver {
    function zkReceive(uint16 srcChainId, address srcAddress, uint64 nonce, bytes calldata payload)
        external;
}
