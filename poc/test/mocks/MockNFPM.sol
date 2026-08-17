// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { MockERC20 } from "./MockERC20.sol";

interface IERC721ReceiverLike {
  function onERC721Received(address, address, uint256, bytes calldata) external returns (bytes4);
}

/// @title MockNFPM
/// @notice Minimal Uniswap-V3-style NonfungiblePositionManager modelled as a token escrow, faithful for
///         exactly the operations SharedV3Strategy invokes: `positions`, `increaseLiquidity`,
///         `decreaseLiquidity`, `collect`, `ownerOf`, `safeTransferFrom`, `factory`.
///
///         Accounting model (matches real Uniswap at the value level):
///           - increaseLiquidity pulls the desired amounts from the caller and books them as position
///             principal (an in-range position absorbs both tokens; a real exploit would use two
///             out-of-range single-sided positions to absorb 100% of each side — identical accounting,
///             it only changes the on-chain footprint, not the value moved).
///           - decreaseLiquidity moves principal into `tokensOwed`.
///           - collect pays `tokensOwed` to the recipient.
///         No fee growth is modelled; the exploit position never earns fees, and it is never valued by
///         the vault while it holds liquidity (that is the whole point — it is untracked).
contract MockNFPM {
  struct Pos {
    address owner;
    address token0;
    address token1;
    uint128 liquidity;
    uint256 amt0; // principal held
    uint256 amt1;
    uint128 owed0; // staged for collect
    uint128 owed1;
  }

  mapping(uint256 => Pos) public pos;
  uint256 public nextId = 1;

  struct IncreaseLiquidityParams {
    uint256 tokenId;
    uint256 amount0Desired;
    uint256 amount1Desired;
    uint256 amount0Min;
    uint256 amount1Min;
    uint256 deadline;
  }

  struct DecreaseLiquidityParams {
    uint256 tokenId;
    uint128 liquidity;
    uint256 amount0Min;
    uint256 amount1Min;
    uint256 deadline;
  }

  struct CollectParams {
    uint256 tokenId;
    address recipient;
    uint128 amount0Max;
    uint128 amount1Max;
  }

  /// @dev Test helper: create an EMPTY position (no liquidity) owned by `to`, in the given pair.
  ///      Mirrors "anyone can obtain a position NFT on a whitelisted NFPM".
  function mintEmpty(address to, address token0, address token1) external returns (uint256 id) {
    id = nextId++;
    pos[id] = Pos(to, token0, token1, 0, 0, 0, 0, 0);
  }

  function factory() external view returns (address) {
    return address(this); // never reached in this PoC (untracked position is never valued while live)
  }

  function ownerOf(uint256 tokenId) external view returns (address) {
    address o = pos[tokenId].owner;
    require(o != address(0), "nonexistent");
    return o;
  }

  function safeTransferFrom(address from, address to, uint256 tokenId) external {
    Pos storage p = pos[tokenId];
    require(p.owner == from, "not owner");
    p.owner = to;
    if (to.code.length > 0) {
      require(
        IERC721ReceiverLike(to).onERC721Received(msg.sender, from, tokenId, "")
          == IERC721ReceiverLike.onERC721Received.selector,
        "receiver"
      );
    }
  }

  function positions(uint256 tokenId)
    external
    view
    returns (
      uint96 nonce,
      address operator,
      address token0,
      address token1,
      uint24 fee,
      int24 tickLower,
      int24 tickUpper,
      uint128 liquidity,
      uint256 feeGrowthInside0LastX128,
      uint256 feeGrowthInside1LastX128,
      uint128 tokensOwed0,
      uint128 tokensOwed1
    )
  {
    Pos storage p = pos[tokenId];
    require(p.owner != address(0), "nonexistent");
    return (0, p.owner, p.token0, p.token1, 3000, -60, 60, p.liquidity, 0, 0, p.owed0, p.owed1);
  }

  function increaseLiquidity(IncreaseLiquidityParams calldata params)
    external
    payable
    returns (uint128 liquidity, uint256 amount0, uint256 amount1)
  {
    Pos storage p = pos[params.tokenId];
    require(p.owner != address(0), "nonexistent");
    // Pull the desired amounts from the caller (the vault, under delegatecall).
    if (params.amount0Desired > 0) {
      MockERC20(p.token0).transferFrom(msg.sender, address(this), params.amount0Desired);
      p.amt0 += params.amount0Desired;
    }
    if (params.amount1Desired > 0) {
      MockERC20(p.token1).transferFrom(msg.sender, address(this), params.amount1Desired);
      p.amt1 += params.amount1Desired;
    }
    liquidity = uint128(params.amount0Desired + params.amount1Desired); // any nonzero handle
    p.liquidity += liquidity;
    return (liquidity, params.amount0Desired, params.amount1Desired);
  }

  function decreaseLiquidity(DecreaseLiquidityParams calldata params)
    external
    payable
    returns (uint256 amount0, uint256 amount1)
  {
    Pos storage p = pos[params.tokenId];
    require(p.owner != address(0), "nonexistent");
    uint128 liq = params.liquidity > p.liquidity ? p.liquidity : params.liquidity;
    // Proportional principal for the removed liquidity → staged into tokensOwed (as real Uniswap does).
    uint256 out0 = p.liquidity == 0 ? 0 : (p.amt0 * liq) / p.liquidity;
    uint256 out1 = p.liquidity == 0 ? 0 : (p.amt1 * liq) / p.liquidity;
    p.amt0 -= out0;
    p.amt1 -= out1;
    p.liquidity -= liq;
    p.owed0 += uint128(out0);
    p.owed1 += uint128(out1);
    return (out0, out1);
  }

  function collect(CollectParams calldata params) external payable returns (uint256 amount0, uint256 amount1) {
    Pos storage p = pos[params.tokenId];
    require(p.owner != address(0), "nonexistent");
    amount0 = params.amount0Max < p.owed0 ? params.amount0Max : p.owed0;
    amount1 = params.amount1Max < p.owed1 ? params.amount1Max : p.owed1;
    p.owed0 -= uint128(amount0);
    p.owed1 -= uint128(amount1);
    if (amount0 > 0) MockERC20(p.token0).transfer(params.recipient, amount0);
    if (amount1 > 0) MockERC20(p.token1).transfer(params.recipient, amount1);
  }
}
