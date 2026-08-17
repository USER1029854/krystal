// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @dev Minimal, faithful ERC20 with configurable decimals. Standard transfer/allowance semantics —
///      nothing exotic; the exploit does not rely on any token quirk.
contract MockERC20 {
  string public name;
  string public symbol;
  uint8 public immutable decimals;
  uint256 public totalSupply;
  mapping(address => uint256) public balanceOf;
  mapping(address => mapping(address => uint256)) public allowance;

  constructor(string memory n, string memory s, uint8 d) {
    name = n;
    symbol = s;
    decimals = d;
  }

  function mint(address to, uint256 amt) external {
    balanceOf[to] += amt;
    totalSupply += amt;
  }

  function approve(address sp, uint256 amt) external returns (bool) {
    allowance[msg.sender][sp] = amt;
    return true;
  }

  function transfer(address to, uint256 amt) external returns (bool) {
    _transfer(msg.sender, to, amt);
    return true;
  }

  function transferFrom(address from, address to, uint256 amt) external returns (bool) {
    uint256 a = allowance[from][msg.sender];
    if (a != type(uint256).max) {
      require(a >= amt, "allowance");
      allowance[from][msg.sender] = a - amt;
    }
    _transfer(from, to, amt);
    return true;
  }

  function _transfer(address from, address to, uint256 amt) internal {
    require(balanceOf[from] >= amt, "balance");
    balanceOf[from] -= amt;
    balanceOf[to] += amt;
  }
}
