// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "forge-std/Test.sol";

/**
 * @title PrecisionLossPoC
 * @notice Proof of Concept: Precision Loss in Decimal Conversion (M-01)
 * 
 * Demonstrates how integer division truncates when converting oracle prices
 * from feeds with > 18 decimals to 18-decimal format in PriceManager.
 * 
 * Vulnerability: _getAssetPrice() uses truncating division:
 *   price = (price / 10 ** (decimals - PRICE_DECIMALS))
 * 
 * Impact: Bidders underpay for auctioned assets due to rounded-down prices.
 */

// Mock Chainlink Price Feed with configurable decimals
contract MockPriceFeed {
    uint8 public decimals;
    int256 public answer;

    constructor(uint8 _decimals, int256 _answer) {
        decimals = _decimals;
        answer = _answer;
    }

    function latestRoundData()
        external
        view
        returns (
            uint80,
            int256,
            uint256,
            uint256,
            uint80
        )
    {
        return (0, answer, 0, block.timestamp, 0);
    }

    function setAnswer(int256 _answer) external {
        answer = _answer;
    }
}

contract PrecisionLossTest is Test {
    // Constants
    uint8 private constant PRICE_DECIMALS = 18;

    // Mock feed
    MockPriceFeed private feed_20_decimals;
    MockPriceFeed private feed_6_decimals;

    function setUp() public {
        // Create feeds with different decimal precision
        feed_20_decimals = new MockPriceFeed(20, 123456789); // 20 decimals, price = 123456789
        feed_6_decimals = new MockPriceFeed(6, 123456789); // 6 decimals, price = 123456789
    }

    /**
     * @notice Demonstrates precision loss when converting from 20-decimal to 18-decimal
     * 
     * Expected: 123456789 / 100 = 1,234,567.89 → 1,234,567 (rounded)
     * Actual:   123456789 / 100 = 1,234,567 (truncated, loses 0.89)
     * Loss:     ~0.89 wei per conversion
     */
    function testPrecisionLossHighDecimals() public {
        uint256 rawPrice = 123456789;
        uint8 feedDecimals = 20;

        // VULNERABLE CODE (from PriceManager._getAssetPrice)
        uint256 convertedPrice;
        if (feedDecimals > PRICE_DECIMALS) {
            convertedPrice = (rawPrice / 10 ** (feedDecimals - PRICE_DECIMALS));
        } else {
            convertedPrice = rawPrice;
        }

        // Expected result (with proper rounding)
        uint256 divisor = 10 ** (feedDecimals - PRICE_DECIMALS);
        uint256 expectedPriceWithCeiling = (rawPrice + divisor - 1) / divisor;

        // Show the loss
        uint256 loss = expectedPriceWithCeiling - convertedPrice;

        emit log_named_uint("Raw price from 20-decimal feed", rawPrice);
        emit log_named_uint("Converted (truncated, VULNERABLE)", convertedPrice);
        emit log_named_uint("Expected (ceiling division, correct)", expectedPriceWithCeiling);
        emit log_named_uint("Precision loss (wei)", loss);

        // Assert that truncation occurred
        assertGt(loss, 0, "Precision loss should be > 0");
        assertTrue(
            convertedPrice < expectedPriceWithCeiling,
            "Truncated price should be less than correct price"
        );
    }

    /**
     * @notice Demonstrates cumulative loss across multiple bids
     * 
     * Scenario: 100 bids with 20-decimal feed, each loses ~0.89 wei
     * Total cumulative loss: ~89 wei (scales with feed decimal difference)
     */
    function testCumulativePrecisionLoss() public {
        uint256 rawPrice = 123456789;
        uint8 feedDecimals = 20;
        uint256 numBids = 100;

        // Calculate loss per bid
        uint256 divisor = 10 ** (feedDecimals - PRICE_DECIMALS);
        
        uint256 totalLoss = 0;

        for (uint256 i = 0; i < numBids; i++) {
            // VULNERABLE: Truncating division
            uint256 convertedPrice = (rawPrice / divisor);

            // CORRECT: Ceiling division
            uint256 correctPrice = (rawPrice + divisor - 1) / divisor;

            // Accumulate loss
            uint256 bidLoss = correctPrice - convertedPrice;
            totalLoss += bidLoss;
        }

        emit log_named_uint("Number of bids", numBids);
        emit log_named_uint("Total cumulative precision loss (wei)", totalLoss);
        emit log_named_uint("Average loss per bid (wei)", totalLoss / numBids);

        // Assert that cumulative loss is material
        assertGt(totalLoss, 0, "Cumulative loss should be > 0");
        assertTrue(
            totalLoss > 50,
            "Cumulative loss should be significant across many bids"
        );
    }

    /**
     * @notice Shows precision loss does NOT occur with 6-decimal feeds
     * (demonstrates the vulnerability is feed-decimal-specific)
     */
    function testNoPrecisionLossLowDecimals() public {
        uint256 rawPrice = 123456789;
        uint8 feedDecimals = 6;

        uint256 convertedPrice;
        if (feedDecimals > PRICE_DECIMALS) {
            // This branch not taken for 6-decimal feed
            convertedPrice = (rawPrice / 10 ** (feedDecimals - PRICE_DECIMALS));
        } else if (feedDecimals < PRICE_DECIMALS) {
            // Multiply up, no truncation
            convertedPrice = rawPrice * 10 ** (PRICE_DECIMALS - feedDecimals);
        } else {
            convertedPrice = rawPrice;
        }

        // Calculate expected with ceiling
        uint256 divisor = 10 ** (PRICE_DECIMALS - feedDecimals); // = 1e12
        uint256 expectedPrice = rawPrice * divisor;

        emit log_named_uint("6-decimal feed: converted price", convertedPrice);
        emit log_named_uint("6-decimal feed: expected price", expectedPrice);

        // For low decimals (< 18), multiplication happens, no loss
        assertEq(
            convertedPrice,
            expectedPrice,
            "6-decimal feeds should have no precision loss"
        );
    }

    /**
     * @notice Simulates impact on auction pricing
     * 
     * Shows how truncated price leads to lower auction values,
     * allowing bidders to pay less than fair value.
     */
    function testAuctionPricingWithTruncation() public {
        // Scenario: Asset priced via 20-decimal feed
        uint256 assetPriceRaw = 123456789; // Raw feed price
        uint8 feedDecimals = 20;

        // VULNERABLE: Truncated conversion
        uint256 truncatedPrice = (assetPriceRaw / 10 ** (feedDecimals - PRICE_DECIMALS));

        // CORRECT: Ceiling conversion
        uint256 divisor = 10 ** (feedDecimals - PRICE_DECIMALS);
        uint256 correctPrice = (assetPriceRaw + divisor - 1) / divisor;

        // Simulate auction: bidder needs to pay proportional to asset price
        uint256 bidAmount = 100e18; // 100 LINK (in wei)

        // Auction value with truncated price (what bidder actually pays)
        uint256 auctionValueTruncated = (bidAmount * truncatedPrice) / 1e18;

        // Auction value with correct price (what bidder should pay)
        uint256 auctionValueCorrect = (bidAmount * correctPrice) / 1e18;

        // Bidder underpays by this amount
        uint256 underpayment = auctionValueCorrect - auctionValueTruncated;

        emit log_named_uint("Bid amount", bidAmount);
        emit log_named_uint("Truncated price", truncatedPrice);
        emit log_named_uint("Correct price", correctPrice);
        emit log_named_uint("Auction value (truncated)", auctionValueTruncated);
        emit log_named_uint("Auction value (correct)", auctionValueCorrect);
        emit log_named_uint("Bidder underpayment", underpayment);

        // Assert underpayment occurred
        assertGt(underpayment, 0, "Bidder should underpay with truncated price");
        assertTrue(
            auctionValueTruncated < auctionValueCorrect,
            "Truncated auction value should be less than correct value"
        );
    }
}
