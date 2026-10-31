//+------------------------------------------------------------------+
//|                                             DailyFadeBasket.mq5 |
//|                 Daily Fade Basket Expert Advisor                  |
//+------------------------------------------------------------------+
#property copyright "Grid Trading EA"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

enum ENUM_BASKET_DIRECTION
{
    BASKET_DIRECTION_BUY  = 0, // Buy
    BASKET_DIRECTION_SELL = 1  // Sell
};

// Input Parameters
input group "=== Internal (do not edit) ==="
input string   EAIdentifier = "DailyFadeBasket";  // EA identifier; a mismatched value (e.g. loaded from another EA's .set file) aborts init

input group "=== Reference Price Entry ==="
input int      ReferenceHour = 1;                 // Reference Hour (server time, 0-23): the open of this hour's bar becomes the reference price
input int      ReferenceMaxDistancePips = 130;    // Max Distance from Reference Price to Allow Nanpin (pips, 0 = no limit)

input group "=== Basic Settings ==="
input ENUM_BASKET_DIRECTION Direction = BASKET_DIRECTION_BUY; // Basket Direction (attach one instance per side, each with its own Magic Number)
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

input group "=== Basket Settings ==="
input bool     OpenNew = true;               // Open New Baskets (false = close-only for an open basket)
input int      MaxGridLevels = 16;           // Max Grid Levels (0 = disabled)
input int      BasketTakeProfitPips = 100;   // Basket Take Profit (pips, volume-weighted avg, 0 = disabled)
input int      ProfitCloseTargetPips = 10;   // Profit Close Target (pips, volume-weighted avg; negative = close even at a loss)
input double   EntryLimitPrice = 0;          // Entry Limit Price (buy: no entry above this price; sell: no entry below this price; 0 = no limit)
input double   NanpinLimitPrice = 0;         // Nanpin Limit Price (buy: no nanpin add above this price; sell: no nanpin add below this price; 0 = no limit)
input int      EntryDistancePips = 0;        // Level-0 Entry Distance from Reference Price (pips; buy: below it, sell: above it; 0 = open at/beyond reference price; negative = allow entry before reaching reference price)
input int      PyramidMaxLevels = 0;         // Pyramid Max Levels (0 = disabled)

input group "=== Pyramiding ==="
input int      PyramidStepPips = 10;           // Pyramid Step (pips): distance beyond the basket's best open price before adding a level
input double   PyramidStepMultiplier = 1.0;    // Pyramid Step Multiplier per Level (1.0 = fixed step)
input double   PyramidLotMultiplier = 1.0;     // Pyramid Lot Multiplier per Level (1.0 = fixed lot)

// Global Variables
CTrade trade;
ulong  basketTickets[];
bool isBuy;
int gridStepPrice;
int pyramidStepPrice;
double pointValue;
double cachedLotSize;
int symbolDigits;
int entryLimitInt;
int nanpinLimitInt;
int maxSpreadPrice;
int referenceMaxDistancePrice;
int entryDistancePrice;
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

string lockName;
bool   lockAcquired = false;

#define LOCK_STALE_SECONDS     180
#define LOCK_HEARTBEAT_SECONDS 30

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
//| Acquire the per-MagicNumber instance lock (terminal global       |
//| variable holding a heartbeat timestamp). Fails if another        |
//| instance refreshed it within LOCK_STALE_SECONDS; a stale lock    |
//| (e.g. after a crash) is taken over. Temp globals are not saved   |
//| across terminal restarts.                                        |
//+------------------------------------------------------------------+
bool AcquireInstanceLock()
{
    lockName = "DailyFadeBasket_Lock_" + IntegerToString(MagicNumber);
    double now = (double)TimeLocal();

    if(GlobalVariableCheck(lockName))
    {
        double last = GlobalVariableGet(lockName);
        if(now - last < LOCK_STALE_SECONDS)
        {
            Print("Error: Another DailyFadeBasket instance with MagicNumber ", MagicNumber,
                  " is already running (last heartbeat ", (long)(now - last), "s ago)");
            return false;
        }
        if(!GlobalVariableSetOnCondition(lockName, now, last))
        {
            Print("Error: Failed to take over stale lock ", lockName, " (another instance took it first)");
            return false;
        }
        Print("Took over stale instance lock ", lockName);
    }
    else if(GlobalVariableTemp(lockName))
        GlobalVariableSet(lockName, now);
    else
    {
        Print("Error: Failed to create instance lock ", lockName, " (error ", GetLastError(), ")");
        return false;
    }

    lockAcquired = true;
    return true;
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

    isBuy         = (Direction == BASKET_DIRECTION_BUY);
    pointValue    = _Point;
    symbolDigits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
    pipFactor     = (symbolDigits == 3 || symbolDigits == 5) ? 10 : 100;
    cachedLotSize = MathMax(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN),
                    MathMin(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX), LotSize));
    gridStepPrice = PipsToInt(GridStepPips);
    pyramidStepPrice = PipsToInt(PyramidStepPips);
    entryLimitInt   = EntryLimitPrice  > 0 ? PriceToInt(EntryLimitPrice)  : 0;
    nanpinLimitInt  = NanpinLimitPrice > 0 ? PriceToInt(NanpinLimitPrice) : 0;
    maxSpreadPrice    = PipsToInt(MaxSpreadPips);
    referenceMaxDistancePrice = PipsToInt(ReferenceMaxDistancePips);
    entryDistancePrice = PipsToInt(EntryDistancePips);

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
    Print("Direction: ", (isBuy ? "buy" : "sell"), "  Magic: ", MagicNumber, "  ", (OpenNew ? "open new" : "close-only"));
    Print("Entry Trigger: capture the ", ReferenceHour, ":00 (server time) open as the daily reference price, ",
          "then open a ", (isBuy ? "buy" : "sell"), " basket once price has moved ", EntryDistancePips,
          (isBuy ? " pips below it" : " pips above it"),
          " (negative = allow entry before price reaches the reference)");
    Print("Nanpin Stop Distance: ", (referenceMaxDistancePrice > 0 ?
          DoubleToString(ReferenceMaxDistancePips, 1) + " pips from the reference price" : "no limit"));
    Print("Grid Step: ", GridStepPips, " pips (", DoubleToString(gridStepPrice * pointValue, symbolDigits),
          ")  Step Multiplier: ", GridStepMultiplier);
    Print("Initial Lot: ", DoubleToString(cachedLotSize, 2),
          "  Multiplier: ", LotMultiplier,
          "  Max Levels: ", (MaxGridLevels == 0 ? "disabled" : IntegerToString(MaxGridLevels)));
    Print("Max Spread: ", (maxSpreadPrice > 0 ? (DoubleToString(MaxSpreadPips, 1) + " pips") : "no limit"));
    Print("Trading Hours: ", (tradingHoursRestricted ?
          StringFormat("%02d:00-%02d:%02d (server time)", TradingStartHour, tradingEndMinutes / 60, tradingEndMinutes % 60) :
          "no restriction"));
    Print("Nanpin Block Hours: ", (nanpinBlockEnabled ?
          StringFormat("%02d:00-%02d:%02d (server time)", NanpinBlockStartHour, nanpinBlockEndMinutes / 60, nanpinBlockEndMinutes % 60) :
          "disabled"));
    Print("Profit Close Window: ", (profitCloseWindowEnabled ?
          StringFormat("%02d:00-%02d:%02d (server time), closes the basket at %d+ pips", ProfitCloseStartHour,
          profitCloseEndMinutes / 60, profitCloseEndMinutes % 60, ProfitCloseTargetPips) :
          "disabled"));
    Print("Basket TP: ", (BasketTakeProfitPips > 0 ? IntegerToString(BasketTakeProfitPips) + " pips" : "disabled"),
          "  Basket SL: ", (BasketStopLossPips > 0 ? IntegerToString(BasketStopLossPips) + " pips" : "disabled"));
    Print("Pyramiding: step ", PyramidStepPips, " pips (x", DoubleToString(PyramidStepMultiplier, 2),
          "/level), lot x", DoubleToString(PyramidLotMultiplier, 2),
          "/level  Max Levels: ", (PyramidMaxLevels == 0 ? "disabled" : IntegerToString(PyramidMaxLevels)));
    Print("Entry Limit: ", (entryLimitInt > 0 ? DoubleToString(EntryLimitPrice, symbolDigits) : "none"),
          "  Nanpin Limit: ", (nanpinLimitInt > 0 ? DoubleToString(NanpinLimitPrice, symbolDigits) : "none"),
          "  Entry Distance from Reference: ", (entryDistancePrice == 0 ? (isBuy ? "at/below reference price" : "at/above reference price") :
          (entryDistancePrice > 0 ? IntegerToString(EntryDistancePips) + " pips" :
          IntegerToString(-EntryDistancePips) + (isBuy ? " pips above reference price allowed" : " pips below reference price allowed"))));

    // OpenNew = false is a pure wind-down of an open basket with no new
    // entries; it is a valid configuration, so it is not rejected here.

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

    if(MaxGridLevels < 0)
    {
        Print("Error: Max grid levels must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(EntryLimitPrice < 0 || NanpinLimitPrice < 0)
    {
        Print("Error: Entry / nanpin limit prices must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BasketTakeProfitPips < 0 || BasketStopLossPips < 0)
    {
        Print("Error: Basket take profit / stop loss must be non-negative");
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

    if(PyramidMaxLevels < 0)
    {
        Print("Error: Pyramid max levels must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    // The lock is skipped in the Strategy Tester (isolated, single instance).
    if(!MQLInfoInteger(MQL_TESTER))
    {
        if(!AcquireInstanceLock())
            return INIT_FAILED;
        EventSetTimer(LOCK_HEARTBEAT_SECONDS);
    }

    Print("Initialization Complete");
    return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    EventKillTimer();
    if(lockAcquired)
        GlobalVariableDel(lockName);
    Print("DailyFadeBasket EA Terminated");
}

//+------------------------------------------------------------------+
//| Timer: refresh the instance lock heartbeat                       |
//+------------------------------------------------------------------+
void OnTimer()
{
    if(lockAcquired)
        GlobalVariableSet(lockName, (double)TimeLocal());
}

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
    UpdateReference();

    int    count = 0;
    double profit = 0;
    int    extremePriceInt = isBuy ? 999999999 : 0;
    int    level0PriceInt = 0;
    int    pyramidCount = 0;
    double pipsProfit = 0;

    CollectBasketData(count, profit, extremePriceInt, level0PriceInt, pyramidCount, pipsProfit);
    ManageBasket(count, profit, extremePriceInt, level0PriceInt, pyramidCount, pipsProfit);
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
//| Single PositionsTotal() pass that fills in the basket's status   |
//| (count, floating profit, volume-weighted average pips profit,    |
//| adverse extreme open price, level-0 open price, pyramid level     |
//| count) for this EA's direction, and caches its tickets in         |
//| basketTickets[] so CloseBasket() can close by ticket instead of   |
//| re-scanning all positions. The mark price is the price a position |
//| of this direction would actually close at (Bid for buy, Ask for   |
//| sell), matching what CloseBasket() will actually realize.         |
//| extremePriceInt is the worst (most adverse) open price, used by   |
//| the nanpin grid; level0PriceInt is the open price of the basket's |
//| level-0 position (comment "Basket L0"), used as the fixed anchor  |
//| for the pyramid add. A position's comment starting with           |
//| "Basket P" (set by OpenGridOrder(..., true)) is a pyramid add and |
//| is counted in pyramidCount, which ManageBasket() subtracts from   |
//| count to get the nanpin-only level count.                         |
//+------------------------------------------------------------------+
void CollectBasketData(int &count, double &profit, int &extremePriceInt, int &level0PriceInt, int &pyramidCount, double &pipsProfit)
{
    ArrayResize(basketTickets, 0);

    double weightedSum = 0, totalVolume = 0;
    int markPriceInt = PriceToInt(SymbolInfoDouble(_Symbol, isBuy ? SYMBOL_BID : SYMBOL_ASK));

    for(int i = PositionsTotal() - 1; i >= 0; i--)
    {
        ulong ticket = PositionGetTicket(i);
        if(ticket <= 0) continue;
        if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
        if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

        bool posIsBuy = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
        if(posIsBuy != isBuy) continue;

        double volume = PositionGetDouble(POSITION_VOLUME);
        int openPrice = PriceToInt(PositionGetDouble(POSITION_PRICE_OPEN));
        string comment = PositionGetString(POSITION_COMMENT);

        count++;
        profit += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
        weightedSum += (isBuy ? (markPriceInt - openPrice) : (openPrice - markPriceInt)) * volume;
        totalVolume += volume;
        if(isBuy ? (openPrice < extremePriceInt) : (openPrice > extremePriceInt)) extremePriceInt = openPrice;
        if(comment == "Basket L0") level0PriceInt = openPrice;
        if(StringFind(comment, "Basket P") == 0) pyramidCount++;

        int n = ArraySize(basketTickets);
        ArrayResize(basketTickets, n + 1);
        basketTickets[n] = ticket;
    }

    pipsProfit = totalVolume > 0 ? (weightedSum / totalVolume) / pipFactor : 0;
}

//+------------------------------------------------------------------+
//| Manage the basket: open the initial position, add grid levels as |
//| price moves further against the basket (nanpin) or in its favor  |
//| (pyramid), and close the whole basket once the take profit /      |
//| stop loss target is reached                                       |
//+------------------------------------------------------------------+
void ManageBasket(int count, double profit, int extremePriceInt, int level0PriceInt, int pyramidCount, double pipsProfit)
{
    int currentPrice = isBuy ? PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_ASK))
                              : PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_BID));

    // A close-only EA never starts a new basket; an already-open one is still
    // managed (grid adds + TP/SL) so it can wind down.
    if(count == 0)
    {
        if(OpenNew && IsWithinTradingHours() && IsWithinLimit(currentPrice) && IsSpreadAllowed() && referenceReady && HasReachedEntryDistance(currentPrice))
        {
            OpenGridOrder(0);
        }
        return;
    }

    if((BasketTakeProfitPips > 0 && pipsProfit >= BasketTakeProfitPips) ||
       (BasketStopLossPips   > 0 && pipsProfit <= -BasketStopLossPips))
    {
        CloseBasket(profit, pipsProfit);
        return;
    }

    if(IsWithinProfitCloseWindow() && pipsProfit >= ProfitCloseTargetPips)
    {
        CloseBasket(profit, pipsProfit);
        return;
    }

    // Nanpin (adverse-move) grid add: counted separately from pyramid adds
    // (nanpinCount = count - pyramidCount) so pyramid levels don't inflate the
    // nanpin step/lot progression (CalculateGridStepPrice/CalculateLotSize) or
    // its own level cap.
    int nanpinCount = count - pyramidCount;
    if(MaxGridLevels > 0 && nanpinCount < MaxGridLevels)
    {
        int stepPrice = CalculateGridStepPrice(nanpinCount);
        bool triggered = isBuy ? (currentPrice <= extremePriceInt - stepPrice)
                                : (currentPrice >= extremePriceInt + stepPrice);

        if(triggered && !IsWithinNanpinBlockHours() && IsSpreadAllowed() && IsWithinReferenceDistance(currentPrice) &&
           IsWithinNanpinLimit(currentPrice))
        {
            OpenGridOrder(nanpinCount);
            return;
        }
    }

    // Pyramid (favorable-move) add: adds further in the basket's profit
    // direction once price clears level0PriceInt (the basket's level-0 open
    // price, a fixed anchor) by a pyramid step - its own step/lot
    // multipliers and level cap, independent of the nanpin progression above.
    // Not gated by IsWithinReferenceDistance(), which is a nanpin-only
    // stop-distance filter. A max level of 0 disables pyramiding entirely,
    // same convention as MaxGridLevels for the nanpin grid.
    if(PyramidMaxLevels > 0 && pyramidCount < PyramidMaxLevels)
    {
        int pyramidStep = CalculatePyramidStepPrice(pyramidCount);
        bool pyramidTriggered = isBuy ? (currentPrice >= level0PriceInt + pyramidStep)
                                       : (currentPrice <= level0PriceInt - pyramidStep);

        if(pyramidTriggered && IsSpreadAllowed())
        {
            OpenGridOrder(pyramidCount, true);
        }
    }
}

//+------------------------------------------------------------------+
//| Nanpin stop-distance filter: once price has moved more than      |
//| ReferenceMaxDistancePips away from the entry basis (either        |
//| direction), grid-level additions are suspended - the basket is    |
//| still monitored for TP/SL and the level-0 entry is unaffected.    |
//| The entry basis is the reference price adjusted by the entry      |
//| distance - referencePriceInt - entryDistancePrice for buy,        |
//| referencePriceInt + entryDistancePrice for sell - i.e. the same   |
//| price level HasReachedEntryDistance() requires price to have      |
//| reached before level 0 may open. 0 = no limit.                    |
//+------------------------------------------------------------------+
bool IsWithinReferenceDistance(int currentPriceInt)
{
    if(referenceMaxDistancePrice <= 0) return true;
    if(!referenceReady) return true;

    int basePriceInt = isBuy ? (referencePriceInt - entryDistancePrice) : (referencePriceInt + entryDistancePrice);
    return MathAbs(currentPriceInt - basePriceInt) <= referenceMaxDistancePrice;
}

//+------------------------------------------------------------------+
//| Fade entry-distance gate for a new basket's level-0 position:    |
//| requires price to have already moved EntryDistancePips below     |
//| (buy) / above (sell) today's reference price before the basket    |
//| may open - a distance of 0 requires price to be at or beyond the |
//| reference price itself (buy: at/below it, sell: at/above it). A   |
//| negative distance relaxes the gate so the basket may open before |
//| price reaches the reference (buy: still up to |distance| pips    |
//| above it; sell: still up to |distance| pips below it). Only      |
//| applies to the position that starts a new basket, not grid-level |
//| additions.                                                        |
//+------------------------------------------------------------------+
bool HasReachedEntryDistance(int currentPriceInt)
{
    if(!referenceReady) return false;

    return isBuy ? (currentPriceInt <= referencePriceInt - entryDistancePrice)
                 : (currentPriceInt >= referencePriceInt + entryDistancePrice);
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
//| (buy: at or below EntryLimitPrice; sell: at or above it); a       |
//| limit of 0 means no restriction. Only applies to the position    |
//| that starts a new basket, not grid-level additions.               |
//+------------------------------------------------------------------+
bool IsWithinLimit(int priceInt)
{
    if(entryLimitInt == 0) return true;
    return isBuy ? (priceInt <= entryLimitInt) : (priceInt >= entryLimitInt);
}

//+------------------------------------------------------------------+
//| Nanpin price limit: no grid-level (nanpin) add above              |
//| NanpinLimitPrice (buy) / below it (sell); 0 = no limit. Level-0   |
//| entry, pyramid adds and basket TP/SL closing are unaffected.      |
//+------------------------------------------------------------------+
bool IsWithinNanpinLimit(int priceInt)
{
    if(nanpinLimitInt == 0) return true;
    return isBuy ? (priceInt <= nanpinLimitInt) : (priceInt >= nanpinLimitInt);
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
//| ProfitCloseDurationHours == 0. Gates the extra exit that closes   |
//| the basket once it reaches ProfitCloseTargetPips, independent of  |
//| BasketTakeProfitPips.                                             |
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
//| Open a market order for the next level of the basket - a nanpin  |
//| (adverse-move) grid add by default, or a pyramid (favorable-move) |
//| add when isPyramid is true, which uses PyramidLotMultiplier for   |
//| lot sizing and a distinct "Basket P%d" comment so                 |
//| CollectBasketData() can count pyramid levels separately from      |
//| nanpin levels.                                                    |
//+------------------------------------------------------------------+
bool OpenGridOrder(int level, bool isPyramid = false)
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
//| Close every position of the basket, by the tickets               |
//| CollectBasketData() already cached this tick - avoids a second   |
//| full PositionsTotal() scan on top of the one CollectBasketData() |
//| just did.                                                         |
//+------------------------------------------------------------------+
void CloseBasket(double profit, double pipsProfit)
{
    double totalLots = 0;
    int    closedCount = 0;
    int    n = ArraySize(basketTickets);

    for(int i = 0; i < n; i++)
    {
        ulong ticket = basketTickets[i];
        if(!PositionSelectByTicket(ticket)) continue;

        totalLots += PositionGetDouble(POSITION_VOLUME);
        if(trade.PositionClose(ticket)) closedCount++;
    }

    Print((isBuy ? "Buy" : "Sell"), " basket closed: ", closedCount, " position(s), ",
          DoubleToString(totalLots, 2), " lots, Profit ", DoubleToString(profit, 2),
          " (", DoubleToString(pipsProfit, 1), " pips)");
}
