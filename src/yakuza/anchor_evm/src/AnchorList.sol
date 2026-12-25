// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

/// @notice Lines that can be added to and never changed or removed. Only a line in one of the forms
/// `yakuza-anchor-v1 <ledger-id> <count> <head>`, `yakuza-grant-v1 <authority> <deploy>` and
/// `yakuza-revoke-v1 <authority> <deploy>` gets in, so nothing added by mistake can spoil the list
/// for its readers. Adding a line that is already held does nothing, so a write or a delivery can be
/// repeated safely.
abstract contract AnchorList {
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
        if (!isAnchorLine(bytes(line)) && !isStatementLine(bytes(line))) revert NotALine();
        if (holds(line)) return;
        held[keccak256(bytes(line))] = true;
        lines.push(line);
        emit Anchored(lines.length - 1, line);
    }

    /// The tag, a space, 64 lowercase hexadecimal digits, a space, a count of 1 to 20 digits with
    /// no leading zero, a space and 64 lowercase hexadecimal digits.
    function isAnchorLine(bytes calldata line) private pure returns (bool) {
        // 17 for the tag and its space, 65 for the id and its space, 65 for the space and head.
        if (line.length < 148 || line.length > 167) return false;
        if (bytes17(line[:17]) != bytes17("yakuza-anchor-v1 ")) return false;
        uint256 countEnd = line.length - 65;
        if (line[81] != " " || line[countEnd] != " ") return false;
        if (!isHex(line[17:81]) || !isHex(line[countEnd + 1:])) return false;
        bytes calldata number = line[82:countEnd];
        if (number.length > 1 && number[0] == "0") return false;
        for (uint256 i = 0; i < number.length; ++i) {
            if (number[i] < "0" || number[i] > "9") return false;
        }
        return true;
    }

    /// `yakuza-grant-v1 ` or `yakuza-revoke-v1 `, 64 lowercase hexadecimal digits, a space and 64
    /// more.
    function isStatementLine(bytes calldata line) private pure returns (bool) {
        // Where the authority starts: after the tag and its space.
        uint256 start;
        if (line.length == 145 && bytes16(line[:16]) == bytes16("yakuza-grant-v1 ")) {
            start = 16;
        } else if (line.length == 146 && bytes17(line[:17]) == bytes17("yakuza-revoke-v1 ")) {
            start = 17;
        } else {
            return false;
        }
        return line[start + 64] == " " && isHex(line[start:start + 64]) && isHex(line[start + 65:]);
    }

    function isHex(bytes calldata digits) private pure returns (bool) {
        for (uint256 i = 0; i < digits.length; ++i) {
            bytes1 digit = digits[i];
            if ((digit < "0" || digit > "9") && (digit < "a" || digit > "f")) return false;
        }
        return true;
    }
}
