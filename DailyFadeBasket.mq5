//+------------------------------------------------------------------+
//|                                             DailyFadeBasket.mq5 |
//|                 Daily Fade Basket Expert Advisor                  |
//+------------------------------------------------------------------+
#property copyright "Grid Trading EA"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

// Input Parameters
input group "=== Internal (do not edit) ==="
input string   EAIdentifier = "DailyFadeBasket";  // EA identifier; a mismatched value (e.g. loaded from another EA's .set file) aborts init

input group "=== Reference Price Entry ==="
input int      ReferenceHour = 1;                 // Reference Hour (server time, 0-23): the open of this hour's bar becomes the reference price
input int      ReferenceMaxDistancePips = 130;    // Max Distance from Reference Price to Allow Nanpin (pips, 0 = no limit)

input group "=== Basic Settings ==="
input double   LotSize = 0.01;              // Initial Lot Size
input double   LotMultiplier = 1.5;         // Lot Multiplier per Grid Level (1.0 = fixed lot)
input int      GridStepPips = 10;           // Grid Step (pips)
input double   GridStepMultiplier = 1.2;    // Grid Step Multiplier per Grid Level (1.0 = fixed step)
input int      BasketStopLossPips = 0;      // Basket Stop Loss (pips, volume-weighted avg, 0 = disabled)
input double   MaxSpreadPips = 1.0;         // Max Spread to Allow New Entries (pips, 0 = no limit)
input int      MagicNumber = 8007;          // Magic Number

input group "=== Trading Hours ==="
input int      TradingStartHour = 1;         // Trading Start Hour (server time, 0-23)
input int      TradingDurationHours = 17;    // Trading Duration (hours after Trading Start Hour; 0 = no restriction)

input group "=== Time-Window Profit Close ==="
input int      ProfitCloseStartHour = 18;    // Profit Close Window Start Hour (server time, 0-23)
input int      ProfitCloseDurationHours = 4; // Profit Close Window Duration (hours after Profit Close Start Hour; 0 = disabled)

input group "=== Nanpin Block Hours ==="
input int      NanpinBlockStartHour = 23;    // Nanpin Block Start Hour (server time, 0-23)
input int      NanpinBlockDurationHours = 2; // Nanpin Block Duration (hours after Nanpin Block Start Hour; no nanpin adds in this window; 0 = disabled)

input group "=== Buy Basket Settings ==="
input bool     BuyOpenNew = true;              // Open New Buy Baskets (false = close-only for an open basket)
input int      BuyMaxGridLevels = 16;          // Buy Max Grid Levels (0 = disabled)
input int      BuyBasketTakeProfitPips = 100;  // Buy Basket Take Profit (pips, volume-weighted avg, 0 = disabled)
input int      BuyProfitCloseTargetPips = 10;  // Buy Profit Close Target (pips, volume-weighted avg; negative = close even at a loss)
input double   BuyUpperLimitPrice = 0;         // Buy Upper Limit Price (0 = no limit)
input double   BuyNanpinUpperLimitPrice = 0;   // Buy Nanpin Upper Limit Price (no nanpin add above this price, 0 = no limit)
input int      BuyEntryDistancePips = 0;       // Buy Level-0 Entry Distance Below Reference Price (pips, 0 = open at/below reference price; negative = allow entry above reference price)
input int      BuyPyramidMaxLevels = 0;        // Buy Pyramid Max Levels (0 = disabled)

input group "=== Sell Basket Settings ==="
input bool     SellOpenNew = true;             // Open New Sell Baskets (false = close-only for an open basket)
input int      SellMaxGridLevels = 16;         // Sell Max Grid Levels (0 = disabled)
input int      SellBasketTakeProfitPips = 100; // Sell Basket Take Profit (pips, volume-weighted avg, 0 = disabled)
input int      SellProfitCloseTargetPips = 10; // Sell Profit Close Target (pips, volume-weighted avg; negative = close even at a loss)
input double   SellLowerLimitPrice = 0;        // Sell Lower Limit Price (0 = no limit)
input double   SellNanpinLowerLimitPrice = 0;  // Sell Nanpin Lower Limit Price (no nanpin add below this price, 0 = no limit)
input int      SellEntryDistancePips = 0;      // Sell Level-0 Entry Distance Above Reference Price (pips, 0 = open at/above reference price; negative = allow entry below reference price)
input int      SellPyramidMaxLevels = 0;       // Sell Pyramid Max Levels (0 = disabled)

input group "=== Pyramiding ==="
input int      PyramidStepPips = 10;           // Pyramid Step (pips): distance beyond the basket's best open price before adding a level
input double   PyramidStepMultiplier = 1.0;    // Pyramid Step Multiplier per Level (1.0 = fixed step)
input double   PyramidLotMultiplier = 1.0;     // Pyramid Lot Multiplier per Level (1.0 = fixed lot)

input group "=== Backtest Notification ==="
input bool     EnableBacktestCompleteNotification = false; // Send a push notification when a Strategy Tester run completes

// Global Variables
CTrade trade;
ulong  buyTickets[];
ulong  sellTickets[];
int gridStepPrice;
int pyramidStepPrice;
double pointValue;
double cachedLotSize;
int symbolDigits;
int buyUpperLimitInt;
int sellLowerLimitInt;
int buyNanpinUpperLimitInt;
int sellNanpinLowerLimitInt;
int maxSpreadPrice;
int referenceMaxDistancePrice;
int buyEntryDistancePrice;
int sellEntryDistancePrice;
int pipFactor;
bool tradingHoursRestricted;
int tradingStartMinutes;
int tradingEndMinutes;
bool nanpinBlockEnabled;
int nanpinBlockStartMinutes;
int nanpinBlockEndMinutes;
bool profitCloseWindowEnabled;
int profitCloseStartMinutes;
int profitCloseEndMinutes;

// Reference price state: the open of the ReferenceHour bar. This EA is
// built to run on an H1 chart (enforced in OnInit), so one new PERIOD_CURRENT
// bar equals one new hour; re-checked on every new bar and refreshed
// whenever that bar's hour equals ReferenceHour, so it updates once per day
// without depending on the calendar date. referenceReady only ever goes
// false->true, on the very first successful capture, so referencePriceInt
// is never left empty for the EA's lifetime - a fresh start immediately
// catches up with the open of the most recent ReferenceHour bar (today's
// if already opened, otherwise yesterday's) instead of waiting for the next
// occurrence.
datetime lastBarTime = 0;
bool referenceReady = false;
int  referencePriceInt = 0;

//+------------------------------------------------------------------+
//| Convert pips to integer price units                              |
//+------------------------------------------------------------------+
int PipsToInt(double pips)
{
    return (int)MathRound(pips * pipFactor);
}

//+------------------------------------------------------------------+
//| Convert double price to integer price                            |
//+------------------------------------------------------------------+
int PriceToInt(double price)
{
    return (int)MathRound(price / pointValue);
}

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
{
    if(EAIdentifier != "DailyFadeBasket")
    {
        Print("Error: This .set file belongs to \"", EAIdentifier, "\", not DailyFadeBasket. Aborting.");
        return INIT_PARAMETERS_INCORRECT;
    }

    trade.SetExpertMagicNumber(MagicNumber);
    trade.SetDeviationInPoints(10);
    trade.SetTypeFilling(ORDER_FILLING_FOK);

    pointValue    = _Point;
    symbolDigits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
    pipFactor     = (symbolDigits == 3 || symbolDigits == 5) ? 10 : 100;
    cachedLotSize = MathMax(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN),
                    MathMin(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX), LotSize));
    gridStepPrice = PipsToInt(GridStepPips);
    pyramidStepPrice = PipsToInt(PyramidStepPips);
    buyUpperLimitInt  = BuyUpperLimitPrice  > 0 ? PriceToInt(BuyUpperLimitPrice)  : 0;
    sellLowerLimitInt = SellLowerLimitPrice > 0 ? PriceToInt(SellLowerLimitPrice) : 0;
    buyNanpinUpperLimitInt  = BuyNanpinUpperLimitPrice  > 0 ? PriceToInt(BuyNanpinUpperLimitPrice)  : 0;
    sellNanpinLowerLimitInt = SellNanpinLowerLimitPrice > 0 ? PriceToInt(SellNanpinLowerLimitPrice) : 0;
    maxSpreadPrice    = PipsToInt(MaxSpreadPips);
    referenceMaxDistancePrice = PipsToInt(ReferenceMaxDistancePips);
    buyEntryDistancePrice  = PipsToInt(BuyEntryDistancePips);
    sellEntryDistancePrice = PipsToInt(SellEntryDistancePips);

    tradingStartMinutes  = TradingStartHour * 60;
    tradingEndMinutes    = (tradingStartMinutes + TradingDurationHours * 60) % 1440;
    tradingHoursRestricted = (tradingStartMinutes != tradingEndMinutes);

    nanpinBlockStartMinutes = NanpinBlockStartHour * 60;
    nanpinBlockEndMinutes   = (nanpinBlockStartMinutes + NanpinBlockDurationHours * 60) % 1440;
    nanpinBlockEnabled      = (nanpinBlockStartMinutes != nanpinBlockEndMinutes);

    profitCloseStartMinutes = ProfitCloseStartHour * 60;
    profitCloseEndMinutes  = (profitCloseStartMinutes + ProfitCloseDurationHours * 60) % 1440;
    profitCloseWindowEnabled = (profitCloseStartMinutes != profitCloseEndMinutes);

    Print("=== DailyFadeBasket EA Initialization ===");
    Print("Entry Trigger: capture the ", ReferenceHour, ":00 (server time) open as the daily reference price, ",
          "then open a buy basket once price has moved ", BuyEntryDistancePips,
          " pips below it and a sell basket once price has moved ", SellEntryDistancePips,
          " pips above it (negative = allow entry before price reaches the reference; each once per day per side)");
    Print("Nanpin Stop Distance: ", (referenceMaxDistancePrice > 0 ?
          DoubleToString(ReferenceMaxDistancePips, 1) + " pips from the reference price" : "no limit"));
    Print("Grid Step: ", GridStepPips, " pips (", DoubleToString(gridStepPrice * pointValue, symbolDigits),
          ")  Step Multiplier: ", GridStepMultiplier);
    Print("Initial Lot: ", DoubleToString(cachedLotSize, 2),
          "  Multiplier: ", LotMultiplier,
          "  Max Levels: buy ", (GetMaxGridLevels(true)  == 0 ? "disabled" : IntegerToString(GetMaxGridLevels(true))),
          " / sell ", (GetMaxGridLevels(false) == 0 ? "disabled" : IntegerToString(GetMaxGridLevels(false))));
    Print("Max Spread: ", (maxSpreadPrice > 0 ? (DoubleToString(MaxSpreadPips, 1) + " pips") : "no limit"));
    Print("Trading Hours: ", (tradingHoursRestricted ?
          StringFormat("%02d:00-%02d:%02d (server time)", TradingStartHour, tradingEndMinutes / 60, tradingEndMinutes % 60) :
          "no restriction"));
    Print("Nanpin Block Hours: ", (nanpinBlockEnabled ?
          StringFormat("%02d:00-%02d:%02d (server time)", NanpinBlockStartHour, nanpinBlockEndMinutes / 60, nanpinBlockEndMinutes % 60) :
          "disabled"));
    Print("Profit Close Window: ", (profitCloseWindowEnabled ?
          StringFormat("%02d:00-%02d:%02d (server time), closes a basket at buy %d+ pips / sell %d+ pips", ProfitCloseStartHour,
          profitCloseEndMinutes / 60, profitCloseEndMinutes % 60,
          BuyProfitCloseTargetPips, SellProfitCloseTargetPips) :
          "disabled"));
    Print("Basket TP: buy ", (BuyBasketTakeProfitPips  > 0 ? IntegerToString(BuyBasketTakeProfitPips)  + " pips" : "disabled"),
          " / sell ", (SellBasketTakeProfitPips > 0 ? IntegerToString(SellBasketTakeProfitPips) + " pips" : "disabled"),
          "  Basket SL: ", (BasketStopLossPips > 0 ? IntegerToString(BasketStopLossPips) + " pips" : "disabled"));
    Print("Pyramiding: step ", PyramidStepPips, " pips (x", DoubleToString(PyramidStepMultiplier, 2),
          "/level), lot x", DoubleToString(PyramidLotMultiplier, 2),
          "/level  Max Levels: buy ", (BuyPyramidMaxLevels  == 0 ? "disabled" : IntegerToString(BuyPyramidMaxLevels)),
          " / sell ", (SellPyramidMaxLevels == 0 ? "disabled" : IntegerToString(SellPyramidMaxLevels)));
    Print("Buy Basket: ", (BuyOpenNew ? "open new" : "close-only"),
          " Upper Limit: ", (buyUpperLimitInt > 0 ? DoubleToString(BuyUpperLimitPrice, symbolDigits) : "none"),
          " Nanpin Upper Limit: ", (buyNanpinUpperLimitInt > 0 ? DoubleToString(BuyNanpinUpperLimitPrice, symbolDigits) : "none"),
          " Entry Distance Below Reference: ", (buyEntryDistancePrice == 0 ? "at/below reference price" :
          (buyEntryDistancePrice > 0 ? IntegerToString(BuyEntryDistancePips) + " pips" : IntegerToString(-BuyEntryDistancePips) + " pips above reference price allowed")));
    Print("Sell Basket: ", (SellOpenNew ? "open new" : "close-only"),
          " Lower Limit: ", (sellLowerLimitInt > 0 ? DoubleToString(SellLowerLimitPrice, symbolDigits) : "none"),
          " Nanpin Lower Limit: ", (sellNanpinLowerLimitInt > 0 ? DoubleToString(SellNanpinLowerLimitPrice, symbolDigits) : "none"),
          " Entry Distance Above Reference: ", (sellEntryDistancePrice == 0 ? "at/above reference price" :
          (sellEntryDistancePrice > 0 ? IntegerToString(SellEntryDistancePips) + " pips" : IntegerToString(-SellEntryDistancePips) + " pips below reference price allowed")));

    // Both sides may be close-only at once: a pure wind-down of open baskets
    // with no new entries is a valid configuration, so it is not rejected here.

    if(_Period != PERIOD_H1)
    {
        Print("Error: This EA must run on an H1 chart");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(ReferenceHour < 0 || ReferenceHour > 23)
    {
        Print("Error: Reference hour must be within 0-23");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(ReferenceMaxDistancePips < 0)
    {
        Print("Error: Reference max distance must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(LotMultiplier <= 0)
    {
        Print("Error: Lot multiplier must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(GridStepMultiplier <= 0)
    {
        Print("Error: Grid step multiplier must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BuyMaxGridLevels < 0 || SellMaxGridLevels < 0)
    {
        Print("Error: Max grid levels values must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BuyNanpinUpperLimitPrice < 0 || SellNanpinLowerLimitPrice < 0)
    {
        Print("Error: Nanpin limit prices must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BuyBasketTakeProfitPips < 0 || SellBasketTakeProfitPips < 0)
    {
        Print("Error: Basket take profit values must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(TradingStartHour < 0 || TradingStartHour > 23)
    {
        Print("Error: Trading start hour must be within 0-23");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(TradingDurationHours < 0)
    {
        Print("Error: Trading duration must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(NanpinBlockStartHour < 0 || NanpinBlockStartHour > 23)
    {
        Print("Error: Nanpin block start hour must be within 0-23");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(NanpinBlockDurationHours < 0)
    {
        Print("Error: Nanpin block duration must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(ProfitCloseStartHour < 0 || ProfitCloseStartHour > 23)
    {
        Print("Error: Profit close window start hour must be within 0-23");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(ProfitCloseDurationHours < 0)
    {
        Print("Error: Profit close window duration must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(PyramidStepPips < 0)
    {
        Print("Error: Pyramid step must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(PyramidStepMultiplier <= 0)
    {
        Print("Error: Pyramid step multiplier must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(PyramidLotMultiplier <= 0)
    {
        Print("Error: Pyramid lot multiplier must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BuyPyramidMaxLevels < 0 || SellPyramidMaxLevels < 0)
    {
        Print("Error: Pyramid max levels values must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    Print("Initialization Complete");
    return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    Print("DailyFadeBasket EA Terminated");
}

//+------------------------------------------------------------------+
//| Called once after an entire optimization run finishes (all       |
//| passes done), in the managing terminal instance. Guarded by       |
//| MQL_OPTIMIZATION so a plain (non-optimization) backtest never     |
//| sends a notification - only a completed optimization does.       |
//+------------------------------------------------------------------+
void OnTesterDeinit()
{
    if(EnableBacktestCompleteNotification && MQLInfoInteger(MQL_OPTIMIZATION))
        SendNotification("DailyFadeBasket: optimization complete");
}

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
    UpdateReference();

    int    buyCount = 0, sellCount = 0;
    double buyProfit = 0, sellProfit = 0;
    int    buyExtremePriceInt = 999999999, sellExtremePriceInt = 0;
    int    buyLevel0PriceInt = 0, sellLevel0PriceInt = 0;
    int    buyPyramidCount = 0, sellPyramidCount = 0;
    double buyPipsProfit = 0, sellPipsProfit = 0;

    CollectBasketData(buyCount, buyProfit, buyExtremePriceInt, buyLevel0PriceInt, buyPyramidCount, buyPipsProfit,
                       sellCount, sellProfit, sellExtremePriceInt, sellLevel0PriceInt, sellPyramidCount, sellPipsProfit);

    ManageBasket(true,  buyCount,  buyProfit,  buyExtremePriceInt,  buyLevel0PriceInt,  buyPyramidCount,  buyPipsProfit);
    ManageBasket(false, sellCount, sellProfit, sellExtremePriceInt, sellLevel0PriceInt, sellPyramidCount, sellPipsProfit);
}

//+------------------------------------------------------------------+
//| Hour component (server time, 0-23) of the given datetime          |
//+------------------------------------------------------------------+
int GetHour(datetime t)
{
    MqlDateTime dt;
    TimeToStruct(t, dt);
    return dt.hour;
}

//+------------------------------------------------------------------+
//| Shift (bars back from the still-forming bar 0) of the most recent |
//| bar whose open lines up with ReferenceHour:00: today's if that    |
//| hour has already opened (including the still-forming bar 0),      |
//| otherwise yesterday's. Assumes one PERIOD_CURRENT bar == one hour |
//| (H1 chart, enforced in OnInit).                                   |
//+------------------------------------------------------------------+
int GetLastReferenceShift()
{
    int shift = GetHour(iTime(_Symbol, PERIOD_CURRENT, 0)) - ReferenceHour;
    if(shift < 0) shift += 24;
    return shift;
}

//+------------------------------------------------------------------+
//| Capture the open of the bar at the given shift into                |
//| referencePriceInt. Leaves the previous value untouched if that    |
//| bar's history isn't available yet (referenceReady stays false     |
//| until the first successful capture, so callers keep retrying).    |
//+------------------------------------------------------------------+
void CaptureReferencePrice(int shift)
{
    double open = iOpen(_Symbol, PERIOD_CURRENT, shift);
    if(open <= 0) return;

    referencePriceInt = PriceToInt(open);
    referenceReady = true;

    Print("Reference price captured for ", TimeToString(iTime(_Symbol, PERIOD_CURRENT, shift), TIME_DATE | TIME_MINUTES));
    Print("Reference price: ", DoubleToString(referencePriceInt * pointValue, symbolDigits));
}

//+------------------------------------------------------------------+
//| Keep referencePriceInt up to date. The reference price itself     |
//| never resets to an empty state: on first run it immediately       |
//| catches up with the most recent ReferenceHour bar's open, and     |
//| afterwards is only re-checked on each new bar, refreshing it as    |
//| soon as a new bar's hour equals ReferenceHour (its open is known   |
//| the instant the bar starts forming, no need to wait for its close).|
//+------------------------------------------------------------------+
void UpdateReference()
{
    if(!referenceReady)
    {
        lastBarTime = iTime(_Symbol, PERIOD_CURRENT, 0);
        CaptureReferencePrice(GetLastReferenceShift());
        return;
    }

    datetime barTime = iTime(_Symbol, PERIOD_CURRENT, 0);
    if(barTime == lastBarTime) return;
    lastBarTime = barTime;

    if(GetHour(barTime) != ReferenceHour) return;

    CaptureReferencePrice(0);
}

//+------------------------------------------------------------------+
//| Single PositionsTotal() pass that fills in both baskets' status  |
//| (count, floating profit, volume-weighted average pips profit,    |
//| adverse extreme open price, level-0 open price, pyramid level     |
//| count) in one scan instead of one scan per direction, and caches  |
//| each basket's tickets in buyTickets[] / sellTickets[] so           |
//| CloseBasket() can close by ticket instead of re-scanning all      |
//| positions. Each side's mark price is the price a position of      |
//| that direction would actually close at (Bid for buy, Ask for     |
//| sell), matching what CloseBasket() will actually realize.         |
//| buyExtremePriceInt/sellExtremePriceInt is the worst (most         |
//| adverse) open price on that side, used by the nanpin grid;        |
//| buyLevel0PriceInt/sellLevel0PriceInt is the open price of the     |
//| basket's level-0 position (comment "Basket L0"), used as the      |
//| fixed anchor for the pyramid add. A position's comment starting   |
//| with "Basket P" (set by OpenGridOrder(..., true)) is a pyramid    |
//| add and is counted in buyPyramidCount/sellPyramidCount, which     |
//| ManageBasket() subtracts from count to get the nanpin-only level  |
//| count.                                                             |
//+------------------------------------------------------------------+
void CollectBasketData(int &buyCount, double &buyProfit, int &buyExtremePriceInt, int &buyLevel0PriceInt, int &buyPyramidCount, double &buyPipsProfit,
                        int &sellCount, double &sellProfit, int &sellExtremePriceInt, int &sellLevel0PriceInt, int &sellPyramidCount, double &sellPipsProfit)
{
    ArrayResize(buyTickets, 0);
    ArrayResize(sellTickets, 0);

    double buyWeightedSum = 0, buyVolume = 0;
    double sellWeightedSum = 0, sellVolume = 0;

    int buyMarkPriceInt  = PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_BID));
    int sellMarkPriceInt = PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_ASK));

    for(int i = PositionsTotal() - 1; i >= 0; i--)
    {
        ulong ticket = PositionGetTicket(i);
        if(ticket <= 0) continue;
        if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
        if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

        ENUM_POSITION_TYPE type = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
        bool isBuy = (type == POSITION_TYPE_BUY);
        double volume = PositionGetDouble(POSITION_VOLUME);
        int openPrice = PriceToInt(PositionGetDouble(POSITION_PRICE_OPEN));
        double posProfit = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
        string comment = PositionGetString(POSITION_COMMENT);
        bool isPyramid = (StringFind(comment, "Basket P") == 0);
        bool isLevel0  = (comment == "Basket L0");

        if(isBuy)
        {
            buyCount++;
            buyProfit += posProfit;
            buyWeightedSum += (buyMarkPriceInt - openPrice) * volume;
            buyVolume += volume;
            if(openPrice < buyExtremePriceInt) buyExtremePriceInt = openPrice;
            if(isLevel0) buyLevel0PriceInt = openPrice;
            if(isPyramid) buyPyramidCount++;

            int n = ArraySize(buyTickets);
            ArrayResize(buyTickets, n + 1);
            buyTickets[n] = ticket;
        }
        else
        {
            sellCount++;
            sellProfit += posProfit;
            sellWeightedSum += (openPrice - sellMarkPriceInt) * volume;
            sellVolume += volume;
            if(openPrice > sellExtremePriceInt) sellExtremePriceInt = openPrice;
            if(isLevel0) sellLevel0PriceInt = openPrice;
            if(isPyramid) sellPyramidCount++;

            int n = ArraySize(sellTickets);
            ArrayResize(sellTickets, n + 1);
            sellTickets[n] = ticket;
        }
    }

    buyPipsProfit  = buyVolume  > 0 ? (buyWeightedSum  / buyVolume)  / pipFactor : 0;
    sellPipsProfit = sellVolume > 0 ? (sellWeightedSum / sellVolume) / pipFactor : 0;
}

//+------------------------------------------------------------------+
//| Manage a basket: open the initial position, add grid levels as   |
//| price moves further against the basket (nanpin) or in its favor  |
//| (pyramid), and close the whole basket once the take profit /      |
//| stop loss target is reached                                       |
//+------------------------------------------------------------------+
void ManageBasket(bool isBuy, int count, double profit, int extremePriceInt, int level0PriceInt, int pyramidCount, double pipsProfit)
{
    int currentPrice = isBuy ? PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_ASK))
                              : PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_BID));

    // A close-only side never starts a new basket; an already-open one is still
    // managed (grid adds + TP/SL) so it can wind down.
    bool openNew = isBuy ? BuyOpenNew : SellOpenNew;

    if(count == 0)
    {
        if(openNew && IsWithinTradingHours() && IsWithinLimit(isBuy, currentPrice) && IsSpreadAllowed() && referenceReady && HasReachedEntryDistance(isBuy, currentPrice))
        {
            OpenGridOrder(isBuy, 0);
        }
        return;
    }

    int basketTakeProfitPips = GetBasketTakeProfitPips(isBuy);
    if((basketTakeProfitPips > 0 && pipsProfit >= basketTakeProfitPips) ||
       (BasketStopLossPips   > 0 && pipsProfit <= -BasketStopLossPips))
    {
        CloseBasket(isBuy, profit, pipsProfit);
        return;
    }

    int profitCloseTargetPips = GetProfitCloseTargetPips(isBuy);
    if(IsWithinProfitCloseWindow() && pipsProfit >= profitCloseTargetPips)
    {
        CloseBasket(isBuy, profit, pipsProfit);
        return;
    }

    // Nanpin (adverse-move) grid add: counted separately from pyramid adds
    // (nanpinCount = count - pyramidCount) so pyramid levels don't inflate the
    // nanpin step/lot progression (CalculateGridStepPrice/CalculateLotSize) or
    // its own level cap.
    int nanpinCount = count - pyramidCount;
    int maxLevels = GetMaxGridLevels(isBuy);
    if(maxLevels > 0 && nanpinCount < maxLevels)
    {
        int stepPrice = CalculateGridStepPrice(nanpinCount);
        bool triggered = isBuy ? (currentPrice <= extremePriceInt - stepPrice)
                                : (currentPrice >= extremePriceInt + stepPrice);

        if(triggered && !IsWithinNanpinBlockHours() && IsSpreadAllowed() && IsWithinReferenceDistance(isBuy, currentPrice) &&
           IsWithinNanpinLimit(isBuy, currentPrice))
        {
            OpenGridOrder(isBuy, nanpinCount);
            return;
        }
    }

    // Pyramid (favorable-move) add: adds further in the basket's profit
    // direction once price clears level0PriceInt (the basket's level-0 open
    // price, a fixed anchor) by a pyramid step - its own step/lot
    // multipliers and level cap, independent of the nanpin progression above.
    // Not gated by IsWithinReferenceDistance(), which is a nanpin-only
    // stop-distance filter. A max level of 0 disables pyramiding for that
    // side entirely, same convention as MaxGridLevels for the nanpin grid.
    int pyramidMaxLevels = GetPyramidMaxLevels(isBuy);
    if(pyramidMaxLevels > 0 && pyramidCount < pyramidMaxLevels)
    {
        int pyramidStep = CalculatePyramidStepPrice(pyramidCount);
        bool pyramidTriggered = isBuy ? (currentPrice >= level0PriceInt + pyramidStep)
                                       : (currentPrice <= level0PriceInt - pyramidStep);

        if(pyramidTriggered && IsSpreadAllowed())
        {
            OpenGridOrder(isBuy, pyramidCount, true);
        }
    }
}

//+------------------------------------------------------------------+
//| Nanpin stop-distance filter: once price has moved more than      |
//| ReferenceMaxDistancePips away from this side's entry basis       |
//| (either direction), grid-level additions are suspended - the     |
//| basket is still monitored for TP/SL and the level-0 entry is     |
//| unaffected. The entry basis is the reference price adjusted by   |
//| this side's entry distance - referencePriceInt - buyEntryDistancePrice |
//| for buy, referencePriceInt + sellEntryDistancePrice for sell -   |
//| i.e. the same price level HasReachedEntryDistance() requires     |
//| price to have reached before level 0 may open. 0 = no limit.     |
//+------------------------------------------------------------------+
bool IsWithinReferenceDistance(bool isBuy, int currentPriceInt)
{
    if(referenceMaxDistancePrice <= 0) return true;
    if(!referenceReady) return true;

    int distancePrice = isBuy ? buyEntryDistancePrice : sellEntryDistancePrice;
    int basePriceInt = isBuy ? (referencePriceInt - distancePrice) : (referencePriceInt + distancePrice);
    return MathAbs(currentPriceInt - basePriceInt) <= referenceMaxDistancePrice;
}

//+------------------------------------------------------------------+
//| Fade entry-distance gate for a new basket's level-0 position:    |
//| requires price to have already moved BuyEntryDistancePips below  |
//| (buy) / SellEntryDistancePips above (sell) today's reference      |
//| price before that side may open - a distance of 0 requires price |
//| to be at or beyond the reference price itself (buy: at/below it, |
//| sell: at/above it). A negative distance relaxes the gate so that |
//| side may open before price reaches the reference (buy: still up  |
//| to |distance| pips above it; sell: still up to |distance| pips   |
//| below it). Only applies to the position that starts a new        |
//| basket, not grid-level additions.                                 |
//+------------------------------------------------------------------+
bool HasReachedEntryDistance(bool isBuy, int currentPriceInt)
{
    if(!referenceReady) return false;

    int distancePrice = isBuy ? buyEntryDistancePrice : sellEntryDistancePrice;
    return isBuy ? (currentPriceInt <= referencePriceInt - distancePrice)
                 : (currentPriceInt >= referencePriceInt + distancePrice);
}

//+------------------------------------------------------------------+
//| Resolve the effective max grid levels for a basket: the          |
//| per-direction BuyMaxGridLevels / SellMaxGridLevels (0 =          |
//| disabled - the nanpin grid has no unlimited mode).               |
//+------------------------------------------------------------------+
int GetMaxGridLevels(bool isBuy)
{
    return isBuy ? BuyMaxGridLevels : SellMaxGridLevels;
}

//+------------------------------------------------------------------+
//| Resolve the effective pyramid max levels for a basket: the        |
//| per-direction BuyPyramidMaxLevels / SellPyramidMaxLevels (0 =     |
//| disabled, same convention as MaxGridLevels for the nanpin grid).  |
//+------------------------------------------------------------------+
int GetPyramidMaxLevels(bool isBuy)
{
    return isBuy ? BuyPyramidMaxLevels : SellPyramidMaxLevels;
}

//+------------------------------------------------------------------+
//| Resolve the effective basket take profit for a basket: the       |
//| per-direction BuyBasketTakeProfitPips / SellBasketTakeProfitPips |
//| (0 = disabled).                                                  |
//+------------------------------------------------------------------+
int GetBasketTakeProfitPips(bool isBuy)
{
    return isBuy ? BuyBasketTakeProfitPips : SellBasketTakeProfitPips;
}

//+------------------------------------------------------------------+
//| Resolve the effective time-window profit close target for a      |
//| basket: the per-direction BuyProfitCloseTargetPips /              |
//| SellProfitCloseTargetPips (always active while the profit close  |
//| window is enabled; negative closes even at a loss).              |
//+------------------------------------------------------------------+
int GetProfitCloseTargetPips(bool isBuy)
{
    return isBuy ? BuyProfitCloseTargetPips : SellProfitCloseTargetPips;
}

//+------------------------------------------------------------------+
//| Calculate the grid step distance required to open the given       |
//| grid level, scaling by GridStepMultiplier per level               |
//+------------------------------------------------------------------+
int CalculateGridStepPrice(int level)
{
    return (int)MathRound(gridStepPrice * MathPow(GridStepMultiplier, MathMax(level - 1, 0)));
}

//+------------------------------------------------------------------+
//| Calculate the pyramid step distance required to open the given    |
//| pyramid level, scaling by PyramidStepMultiplier per level          |
//+------------------------------------------------------------------+
int CalculatePyramidStepPrice(int level)
{
    return (int)MathRound(pyramidStepPrice * MathPow(PyramidStepMultiplier, MathMax(level - 1, 0)));
}

//+------------------------------------------------------------------+
//| Check whether a price is within the basket's initial-entry limit |
//| (buy: at or below BuyUpperLimitPrice; sell: at or above           |
//| SellLowerLimitPrice); a limit of 0 means no restriction. Only    |
//| applies to the position that starts a new basket, not grid-level |
//| additions.                                                        |
//+------------------------------------------------------------------+
bool IsWithinLimit(bool isBuy, int priceInt)
{
    if(isBuy) return buyUpperLimitInt == 0 || priceInt <= buyUpperLimitInt;
    return sellLowerLimitInt == 0 || priceInt >= sellLowerLimitInt;
}

//+------------------------------------------------------------------+
//| Nanpin price limit: no grid-level (nanpin) add above              |
//| BuyNanpinUpperLimitPrice (buy) / below SellNanpinLowerLimitPrice  |
//| (sell); 0 = no limit. Level-0 entry, pyramid adds and basket      |
//| TP/SL closing are unaffected.                                     |
//+------------------------------------------------------------------+
bool IsWithinNanpinLimit(bool isBuy, int priceInt)
{
    if(isBuy) return buyNanpinUpperLimitInt == 0 || priceInt <= buyNanpinUpperLimitInt;
    return sellNanpinLowerLimitInt == 0 || priceInt >= sellNanpinLowerLimitInt;
}

//+------------------------------------------------------------------+
//| Check whether the current spread allows new entries               |
//+------------------------------------------------------------------+
bool IsSpreadAllowed()
{
    if(maxSpreadPrice == 0) return true;
    int spreadPrice = (int)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
    return spreadPrice <= maxSpreadPrice;
}

//+------------------------------------------------------------------+
//| Check whether the current server time falls within the level-0   |
//| entry window (wraps past midnight if start > end); gates only the |
//| level-0 position that starts a new basket, not nanpin/pyramid     |
//| adds or basket closing                                            |
//+------------------------------------------------------------------+
bool IsWithinTradingHours()
{
    if(!tradingHoursRestricted) return true;

    MqlDateTime dt;
    TimeToStruct(TimeCurrent(), dt);
    int nowMinutes = dt.hour * 60 + dt.min;

    if(tradingStartMinutes < tradingEndMinutes)
        return nowMinutes >= tradingStartMinutes && nowMinutes < tradingEndMinutes;

    return nowMinutes >= tradingStartMinutes || nowMinutes < tradingEndMinutes;
}

//+------------------------------------------------------------------+
//| Check whether the current server time falls within the nanpin    |
//| block window (wraps past midnight if start > end); blocks only    |
//| nanpin (grid) adds, disabled when NanpinBlockDurationHours == 0   |
//+------------------------------------------------------------------+
bool IsWithinNanpinBlockHours()
{
    if(!nanpinBlockEnabled) return false;

    MqlDateTime dt;
    TimeToStruct(TimeCurrent(), dt);
    int nowMinutes = dt.hour * 60 + dt.min;

    if(nanpinBlockStartMinutes < nanpinBlockEndMinutes)
        return nowMinutes >= nanpinBlockStartMinutes && nowMinutes < nanpinBlockEndMinutes;

    return nowMinutes >= nanpinBlockStartMinutes || nowMinutes < nanpinBlockEndMinutes;
}

//+------------------------------------------------------------------+
//| Check whether the current server time falls within the profit    |
//| close window (wraps past midnight if start > end, same           |
//| convention as IsWithinTradingHours()); disabled when               |
//| ProfitCloseDurationHours == 0. Gates the extra exit that closes a |
//| basket once it reaches its side's                                 |
//| BuyProfitCloseTargetPips/SellProfitCloseTargetPips, independent   |
//| of BuyBasketTakeProfitPips/SellBasketTakeProfitPips.              |
//+------------------------------------------------------------------+
bool IsWithinProfitCloseWindow()
{
    if(!profitCloseWindowEnabled) return false;

    MqlDateTime dt;
    TimeToStruct(TimeCurrent(), dt);
    int nowMinutes = dt.hour * 60 + dt.min;

    if(profitCloseStartMinutes < profitCloseEndMinutes)
        return nowMinutes >= profitCloseStartMinutes && nowMinutes < profitCloseEndMinutes;

    return nowMinutes >= profitCloseStartMinutes || nowMinutes < profitCloseEndMinutes;
}

//+------------------------------------------------------------------+
//| Calculate lot size for a grid level, scaling by LotMultiplier    |
//| from the fixed base cachedLotSize (LotSize clamped at OnInit)    |
//+------------------------------------------------------------------+
double CalculateLotSize(int level)
{
    double lot = cachedLotSize * MathPow(LotMultiplier, level);

    double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
    double lotMin  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
    double lotMax  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

    lot = MathRound(lot / lotStep) * lotStep;
    return MathMax(lotMin, MathMin(lotMax, lot));
}

//+------------------------------------------------------------------+
//| Calculate lot size for a pyramid level, scaling by                |
//| PyramidLotMultiplier from the fixed base cachedLotSize            |
//+------------------------------------------------------------------+
double CalculatePyramidLotSize(int level)
{
    double lot = cachedLotSize * MathPow(PyramidLotMultiplier, level);

    double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
    double lotMin  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
    double lotMax  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

    lot = MathRound(lot / lotStep) * lotStep;
    return MathMax(lotMin, MathMin(lotMax, lot));
}

//+------------------------------------------------------------------+
//| Open a market order for the next level of a basket - a nanpin    |
//| (adverse-move) grid add by default, or a pyramid (favorable-move) |
//| add when isPyramid is true, which uses PyramidLotMultiplier for   |
//| lot sizing and a distinct "Basket P%d" comment so                 |
//| CollectBasketData() can count pyramid levels separately from      |
//| nanpin levels.                                                    |
//+------------------------------------------------------------------+
bool OpenGridOrder(bool isBuy, int level, bool isPyramid = false)
{
    double lot = isPyramid ? CalculatePyramidLotSize(level) : CalculateLotSize(level);
    string comment = StringFormat(isPyramid ? "Basket P%d" : "Basket L%d", level);

    bool result = isBuy ? trade.Buy(lot, _Symbol, 0, 0, 0, comment)
                         : trade.Sell(lot, _Symbol, 0, 0, 0, comment);

    if(result)
        Print((isBuy ? "Buy" : "Sell"), " ", (isPyramid ? "pyramid" : "grid"), " order opened: Level ", level, " Lot ", DoubleToString(lot, 2));
    else
        Print((isBuy ? "Buy" : "Sell"), " ", (isPyramid ? "pyramid" : "grid"), " order failed: ", trade.ResultRetcode(), " - ", trade.ResultRetcodeDescription());

    return result;
}

//+------------------------------------------------------------------+
//| Close every position belonging to a basket, by the tickets       |
//| CollectBasketData() already cached this tick - avoids a second   |
//| full PositionsTotal() scan on top of the one CollectBasketData() |
//| just did.                                                         |
//+------------------------------------------------------------------+
void CloseBasket(bool isBuy, double profit, double pipsProfit)
{
    double totalLots = 0;
    int    closedCount = 0;
    int    n = isBuy ? ArraySize(buyTickets) : ArraySize(sellTickets);

    for(int i = 0; i < n; i++)
    {
        ulong ticket = isBuy ? buyTickets[i] : sellTickets[i];
        if(!PositionSelectByTicket(ticket)) continue;

        totalLots += PositionGetDouble(POSITION_VOLUME);
        if(trade.PositionClose(ticket)) closedCount++;
    }

    Print((isBuy ? "Buy" : "Sell"), " basket closed: ", closedCount, " position(s), ",
          DoubleToString(totalLots, 2), " lots, Profit ", DoubleToString(profit, 2),
          " (", DoubleToString(pipsProfit, 1), " pips)");
}
