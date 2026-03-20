# M-02: CowSwap Vault Relayer Approval Mismatch Causes Settlement Failures

**Severity:** MEDIUM

## Summary

The `GPV2CompatibleAuction` contract approves the CowSwap vault relayer for the asset balance at auction start. However, if the asset balance increases during the auction (via external transfers or contract mechanisms), the vault relayer's approval becomes insufficient. This causes CowSwap order settlement to fail and leaves the auction in an inconsistent state.

## Vulnerability Details

### Root Cause

When a new auction starts, the contract approves the vault relayer to transfer the current balance:

```solidity
// src/GPV2CompatibleAuction.sol:119-124
function _onAuctionStart(address asset) internal override {
  super._onAuctionStart(asset);
  
  IERC20(asset).forceApprove(
    i_gpV2VaultRelayer, 
    IERC20(asset).balanceOf(address(this))  // ← Snapshot of balance
  );
}
```

**Key Issue:** The approval is a **static snapshot** of the balance at that moment. If the balance increases during the auction, the approval becomes insufficient.

### Balance Can Increase During Auction

The auctioned asset balance can increase in several ways:

1. **Direct ERC20 Transfer** — Anyone can transfer tokens to the contract:
   ```solidity
   IERC20(assetIn).transfer(auctionContract, 100 tokens);
   ```

2. **Callback Deposits** — During `bid()`, the callback can deposit additional tokens:
   ```solidity
   function auctionCallback(...) {
     IERC20(assetIn).transfer(auctionContract, extraTokens);
   }
   ```

3. **Return from Failed Orders** — Tokens may be returned if a previous settlement fails.

### The Approval Validation Gap

In `isValidSignature()` (lines 156–198), the contract validates order amounts but **NOT approval sufficiency**:

```solidity
// src/GPV2CompatibleAuction.sol:156-198
function isValidSignature(bytes32 hash, bytes memory signature) 
  external view whenNotPaused returns (bytes4 magicValue) 
{
  GPv2Order.Data memory order = abi.decode(signature, (GPv2Order.Data));
  
  // ... validation checks ...
  
  uint256 assetInBalance = order.sellToken.balanceOf(address(this));
  if (order.sellAmount > assetInBalance) {
    revert InsufficientAssetInBalance(...);  // ✓ Checks balance
  }
  
  // ✗ MISSING: Checks if vault relayer has approval >= order.sellAmount
  
  return IERC1271.isValidSignature.selector;
}
```

**The check validates:** `order.sellAmount <= balance`  
**Missing check:** `vaultRelayerAllowance >= order.sellAmount`

### Attack Scenario

```
T0: Auction starts for 1000 USDC
    - Balance: 1000 USDC
    - Vault relayer approved for: 1000 USDC

T1: External transfer sends 500 USDC to contract
    - Balance: 1500 USDC
    - Vault relayer approved for: 1000 USDC (unchanged)

T2: CowSwap order arrives for 1200 USDC
    - isValidSignature checks: 1200 <= 1500 ✓
    - Returns VALID_SIGNATURE ✓

T3: CowSwap settlement executes
    - Tries: vault.transferFrom(contract, solver, 1200 USDC)
    - Vault relayer only approved for: 1000 USDC
    ✗ REVERTS: "ERC20: insufficient allowance"

T4: Auction stuck in inconsistent state
    - Order failed
    - 1500 USDC trapped in contract
    - Cannot settle or recover normally
```

## Impact

### Operational Impact

- **Settlement Failure:** CowSwap orders cannot complete when balance > approved amount
- **Auction Stall:** Auction cannot progress to settlement
- **Fund Trapping:** Tokens accumulate and require manual emergency withdrawal
- **Duration Issue:** Auction runs full duration before ending; no early exit

### Financial Impact

**Amount:** Unbounded (depends on external transfers)

Example:
- Auction holds 1000 USDC, approved to vault relayer
- 10 USDC sent to contract externally (permissionless)
- Suddenly any order > 1000 USDC fails
- In high-volume auctions, could trap $10k–$100k+ in value

### Attack Path

1. Attacker identifies a live auction
2. Attacker sends tokens directly to the contract (no access control blocks this)
3. Existing CowSwap orders fail during settlement
4. Auction cannot progress until its full duration expires
5. Manual recovery required via emergency withdrawal

## Code References

**Vulnerable code:**
- File: `src/GPV2CompatibleAuction.sol`
- Lines: 116–124 (approval in `_onAuctionStart`)
- Lines: 156–198 (missing check in `isValidSignature`)

```solidity
// VULNERABLE: Approval snapshot
function _onAuctionStart(address asset) internal override {
  IERC20(asset).forceApprove(i_gpV2VaultRelayer, IERC20(asset).balanceOf(address(this)));
}

// MISSING: Approval validation in isValidSignature
// Should check: vault relayer allowance >= order.sellAmount
```

## Recommended Fix

### Solution 1: Add Approval Check to isValidSignature (Recommended)

```solidity
function isValidSignature(bytes32 hash, bytes memory signature) 
  external view whenNotPaused returns (bytes4 magicValue) 
{
  GPv2Order.Data memory order = abi.decode(signature, (GPv2Order.Data));
  
  // ... existing validations ...
  
  // NEW: Check vault relayer approval
  uint256 currentApproval = order.sellToken.allowance(
    address(this), 
    i_gpV2VaultRelayer
  );
  if (order.sellAmount > currentApproval) {
    revert InsufficientApproval(order.sellAmount, currentApproval);
  }
  
  return IERC1271.isValidSignature.selector;
}
```

### Solution 2: Re-Approve Before Settlement

Add a hook to update approval before CowSwap settlement:

```solidity
function _onAuctionEnd(address asset, bool hasFeeAggregator) 
  internal override 
{
  super._onAuctionEnd(asset, hasFeeAggregator);
  
  // Update approval to current balance before settlement
  uint256 currentBalance = IERC20(asset).balanceOf(address(this));
  if (currentBalance > 0) {
    IERC20(asset).forceApprove(i_gpV2VaultRelayer, currentBalance);
  }
  
  // Then revoke
  IERC20(asset).forceApprove(i_gpV2VaultRelayer, 0);
}
```

---

**Submitted by:** Dr Nikhil Varma  
**Date:** March 20, 2026
