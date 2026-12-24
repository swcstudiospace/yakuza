// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

/// @notice Anchor lines that can be added to and never changed or removed. Adding a line that is
/// already held does nothing, so a write or a delivery can be repeated safely.
abstract contract AnchorList {
    /// @notice The longest anchor line: the tag, an id, a count of 20 digits, a head and spaces.
    uint256 public constant LONGEST = 167;
    /// @notice The most lines that one call of `page` returns.
    uint256 public constant PAGE = 500;

    string[] private lines;
    mapping(bytes32 lineHash => bool isHeld) private held;

    event Anchored(uint256 indexed index, string line);

    error NotALine();

    /// @notice How many lines are held.
    function count() external view returns (uint256) {
        return lines.length;
    }

    /// @notice Whether this line is held.
    function holds(string calldata line) public view returns (bool) {
        return held[keccak256(bytes(line))];
    }

    /// @notice The lines from `start` on, oldest first, `PAGE` at most. None past the end.
    function page(uint256 start) external view returns (string[] memory found) {
        uint256 end = lines.length;
        if (start >= end) return new string[](0);
        if (end - start > PAGE) end = start + PAGE;
        found = new string[](end - start);
        for (uint256 i = start; i < end; ++i) {
            found[i - start] = lines[i];
        }
    }

    function add(string calldata line) internal {
        uint256 length = bytes(line).length;
        if (length == 0 || length > LONGEST) revert NotALine();
        if (holds(line)) return;
        held[keccak256(bytes(line))] = true;
        lines.push(line);
        emit Anchored(lines.length - 1, line);
    }
}
