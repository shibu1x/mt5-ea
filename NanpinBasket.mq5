//+------------------------------------------------------------------+
//|                                             NanpinBasket.mq5 |
//|                 Nanpin Basket Expert Advisor                  |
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
input group "=== 1. General ==="
input string   EAIdentifier = "NanpinBasket";  // EA identifier (do not edit); a mismatched value (e.g. from another EA's .set file) aborts init
input ENUM_BASKET_DIRECTION Direction = BASKET_DIRECTION_BUY; // Basket Direction (attach one instance per side, each with its own Magic Number)
input int      MagicNumber = 8100;          // Magic Number
input bool     AllowNewBaskets = true;      // Allow New Baskets (false = close-only: an open basket still averages down and exits)

input group "=== 2. Entry (level 0) ==="
input double   LotSize = 0.01;              // Initial Lot Size
input double   EntryLimitPrice = 0;         // Entry Limit Price (required, > 0; buy: no entry above this price; sell: no entry below this price)
input double   MaxSpreadPips = 1.1;         // Max Spread to Allow New Entries and Adds (pips, 0 = no limit)
input int      TradingStartHour = 1;          // Trading Window Start Hour (server time, 0-23; gates level-0 entry and nanpin adds)
input int      TradingDurationHours = 22;     // Trading Window Duration (hours after start; 0 = no restriction)

input group "=== 3. Nanpin (adverse-move adds) ==="
input int      NanpinMaxLevels = 16;         // Nanpin Max Levels (0 = no nanpin adds)
input double   NanpinLimitPrice = 0;         // Nanpin Limit Price (buy: no add above this price; sell: no add below this price; 0 = no limit)
input int      NanpinStepPips = 10;          // Nanpin Step (pips): adverse move before adding the first level
input double   NanpinStepMultiplier = 1.2;   // Nanpin Step Multiplier per Level (1.0 = fixed step)
input double   NanpinLotMultiplier = 1.5;    // Nanpin Lot Multiplier per Level (1.0 = fixed lot)

input group "=== 4. Basket Exit ==="
input int      BasketTakeProfitPips = 100;   // Basket Take Profit (pips, volume-weighted avg, 0 = disabled)
input double   BasketTakeProfitPrice = 0;   // Basket Take Profit Price (buy: close when Bid >= price; sell: close when Ask <= price; 0 = disabled)
input int      BasketStopLossPips = 0;      // Basket Stop Loss (pips, volume-weighted avg, 0 = disabled)

input group "=== 5. Time-Window Profit Close ==="
input int      ProfitCloseStartHour = 19;    // Profit Close Window Start Hour (server time, 0-23)
input int      ProfitCloseDurationHours = 0; // Profit Close Window Duration (hours after start; 0 = disabled)
input int      ProfitCloseTargetPips = 10;   // Profit Close Target (pips, volume-weighted avg; negative = close even at a loss)

input group "=== 6. Notification ==="
input bool     EmailOnClose = false;         // Email when a basket is closed (requires Tools > Options > Email setup)

// Global Variables
CTrade trade;
ulong  basketTickets[];
bool isBuy;
int nanpinStepPrice;
double pointValue;
double cachedLotSize;
int symbolDigits;
int entryLimitInt;
int nanpinLimitInt;
int takeProfitPriceInt;
int maxSpreadPrice;
int pipFactor;
bool tradingHoursRestricted;
int tradingStartMinutes;
int tradingEndMinutes;
bool profitCloseWindowEnabled;
int profitCloseStartMinutes;
int profitCloseEndMinutes;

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
    lockName = "NanpinBasket_Lock_" + IntegerToString(MagicNumber);
    double now = (double)TimeLocal();

    if(GlobalVariableCheck(lockName))
    {
        double last = GlobalVariableGet(lockName);
        if(now - last < LOCK_STALE_SECONDS)
        {
            Print("Error: Another NanpinBasket instance with MagicNumber ", MagicNumber,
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
    if(EAIdentifier != "NanpinBasket")
    {
        Print("Error: This .set file belongs to \"", EAIdentifier, "\", not NanpinBasket. Aborting.");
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
    nanpinStepPrice = PipsToInt(NanpinStepPips);
    entryLimitInt   = PriceToInt(EntryLimitPrice);
    nanpinLimitInt  = NanpinLimitPrice > 0 ? PriceToInt(NanpinLimitPrice) : 0;
    takeProfitPriceInt = BasketTakeProfitPrice > 0 ? PriceToInt(BasketTakeProfitPrice) : 0;
    maxSpreadPrice    = PipsToInt(MaxSpreadPips);

    tradingStartMinutes  = TradingStartHour * 60;
    tradingEndMinutes    = (tradingStartMinutes + TradingDurationHours * 60) % 1440;
    tradingHoursRestricted = (tradingStartMinutes != tradingEndMinutes);

    profitCloseStartMinutes = ProfitCloseStartHour * 60;
    profitCloseEndMinutes  = (profitCloseStartMinutes + ProfitCloseDurationHours * 60) % 1440;
    profitCloseWindowEnabled = (profitCloseStartMinutes != profitCloseEndMinutes);

    Print("=== NanpinBasket EA Initialization ===");
    Print("Direction: ", (isBuy ? "buy" : "sell"), "  Magic: ", MagicNumber, "  ", (AllowNewBaskets ? "open new" : "close-only"));
    Print("Entry Trigger: open a ", (isBuy ? "buy" : "sell"), " basket immediately at market (no reference price)");
    Print("Nanpin Step: ", NanpinStepPips, " pips (", DoubleToString(nanpinStepPrice * pointValue, symbolDigits),
          ")  Nanpin Step Multiplier: ", NanpinStepMultiplier);
    Print("Initial Lot: ", DoubleToString(cachedLotSize, 2),
          "  Nanpin Lot Multiplier: ", NanpinLotMultiplier,
          "  Max Levels: ", (NanpinMaxLevels == 0 ? "disabled" : IntegerToString(NanpinMaxLevels)));
    Print("Max Spread: ", (maxSpreadPrice > 0 ? (DoubleToString(MaxSpreadPips, 1) + " pips") : "no limit"));
    Print("Trading Hours (entry + nanpin): ", (tradingHoursRestricted ?
          StringFormat("%02d:00-%02d:%02d (server time)", TradingStartHour, tradingEndMinutes / 60, tradingEndMinutes % 60) :
          "no restriction"));
    Print("Profit Close Window: ", (profitCloseWindowEnabled ?
          StringFormat("%02d:00-%02d:%02d (server time), closes the basket at %d+ pips", ProfitCloseStartHour,
          profitCloseEndMinutes / 60, profitCloseEndMinutes % 60, ProfitCloseTargetPips) :
          "disabled"));
    Print("Basket TP: ", (BasketTakeProfitPips > 0 ? IntegerToString(BasketTakeProfitPips) + " pips" : "disabled"),
          "  Basket TP Price: ", (takeProfitPriceInt > 0 ? DoubleToString(BasketTakeProfitPrice, symbolDigits) : "disabled"),
          "  Basket SL: ", (BasketStopLossPips > 0 ? IntegerToString(BasketStopLossPips) + " pips" : "disabled"));
    Print("Entry Limit: ", DoubleToString(EntryLimitPrice, symbolDigits),
          "  Nanpin Limit: ", (nanpinLimitInt > 0 ? DoubleToString(NanpinLimitPrice, symbolDigits) : "none"));

    // AllowNewBaskets = false is a pure wind-down of an open basket with no new
    // entries; it is a valid configuration, so it is not rejected here.

    if(NanpinLotMultiplier <= 0)
    {
        Print("Error: Lot multiplier must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(NanpinStepMultiplier <= 0)
    {
        Print("Error: Nanpin step multiplier must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(NanpinMaxLevels < 0)
    {
        Print("Error: Nanpin max levels must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(EntryLimitPrice <= 0)
    {
        Print("Error: Entry limit price must be positive");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(NanpinLimitPrice < 0)
    {
        Print("Error: Nanpin limit price must be non-negative");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BasketTakeProfitPrice < 0)
    {
        Print("Error: Basket take profit price must be non-negative");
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
    Print("NanpinBasket EA Terminated");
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
    int    count = 0;
    double profit = 0;
    int    extremePriceInt = isBuy ? 999999999 : 0;
    double pipsProfit = 0;

    CollectBasketData(count, profit, extremePriceInt, pipsProfit);
    ManageBasket(count, profit, extremePriceInt, pipsProfit);
}

//+------------------------------------------------------------------+
//| Single PositionsTotal() pass that fills in the basket's status   |
//| (count, floating profit, volume-weighted average pips profit,    |
//| adverse extreme open price) for this EA's direction, and caches  |
//| its tickets in basketTickets[] so CloseBasket() can close by ticket instead of   |
//| re-scanning all positions. The mark price is the price a position |
//| of this direction would actually close at (Bid for buy, Ask for   |
//| sell), matching what CloseBasket() will actually realize.         |
//| extremePriceInt is the worst (most adverse) open price, used by   |
//| the nanpin ladder.                                                |
//+------------------------------------------------------------------+
void CollectBasketData(int &count, double &profit, int &extremePriceInt, double &pipsProfit)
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

        count++;
        profit += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
        weightedSum += (isBuy ? (markPriceInt - openPrice) : (openPrice - markPriceInt)) * volume;
        totalVolume += volume;
        if(isBuy ? (openPrice < extremePriceInt) : (openPrice > extremePriceInt)) extremePriceInt = openPrice;

        int n = ArraySize(basketTickets);
        ArrayResize(basketTickets, n + 1);
        basketTickets[n] = ticket;
    }

    pipsProfit = totalVolume > 0 ? (weightedSum / totalVolume) / pipFactor : 0;
}

//+------------------------------------------------------------------+
//| Manage the basket: open the initial position, add nanpin levels as |
//| price moves further against the basket, and close the whole      |
//| basket once the take profit / stop loss target is reached        |
//+------------------------------------------------------------------+
void ManageBasket(int count, double profit, int extremePriceInt, double pipsProfit)
{
    int currentPrice = isBuy ? PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_ASK))
                              : PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_BID));

    // A close-only EA never starts a new basket; an already-open one is still
    // managed (nanpin adds + TP/SL) so it can wind down.
    if(count == 0)
    {
        if(AllowNewBaskets && IsWithinTradingHours() && IsWithinLimit(currentPrice) && IsSpreadAllowed())
        {
            OpenBasketOrder(0);
        }
        return;
    }

    // Exit-side price: Bid closes a buy basket, Ask closes a sell basket
    int exitPrice = isBuy ? PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_BID))
                          : PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_ASK));
    bool tpPriceHit = takeProfitPriceInt > 0 &&
                      (isBuy ? (exitPrice >= takeProfitPriceInt) : (exitPrice <= takeProfitPriceInt));

    if(tpPriceHit ||
       (BasketTakeProfitPips > 0 && pipsProfit >= BasketTakeProfitPips) ||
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

    // Nanpin (adverse-move) add
    int nanpinCount = count;
    if(NanpinMaxLevels > 0 && nanpinCount < NanpinMaxLevels)
    {
        int stepPrice = CalculateNanpinStepPrice(nanpinCount);
        bool triggered = isBuy ? (currentPrice <= extremePriceInt - stepPrice)
                                : (currentPrice >= extremePriceInt + stepPrice);

        if(triggered && IsWithinTradingHours() && IsSpreadAllowed() &&
           IsWithinNanpinLimit(currentPrice))
        {
            OpenBasketOrder(nanpinCount);
            return;
        }
    }
}

//+------------------------------------------------------------------+
//| Calculate the nanpin step distance required to open the given       |
//| nanpin level, scaling by NanpinStepMultiplier per level             |
//+------------------------------------------------------------------+
int CalculateNanpinStepPrice(int level)
{
    return (int)MathRound(nanpinStepPrice * MathPow(NanpinStepMultiplier, MathMax(level - 1, 0)));
}

//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Check whether a price is within the basket's initial-entry limit |
//| (buy: at or below EntryLimitPrice; sell: at or above it). Only    |
//| applies to the position that starts a new basket, not nanpin      |
//| additions.                                                        |
//+------------------------------------------------------------------+
bool IsWithinLimit(int priceInt)
{
    return isBuy ? (priceInt <= entryLimitInt) : (priceInt >= entryLimitInt);
}

//+------------------------------------------------------------------+
//| Nanpin price limit: no nanpin add above              |
//| NanpinLimitPrice (buy) / below it (sell); 0 = no limit. Level-0   |
//| entry and basket TP/SL closing are unaffected.                    |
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
//| Check whether the current server time falls within the trading   |
//| window (wraps past midnight if start > end); gates the level-0   |
//| entry and nanpin adds, not basket closing                        |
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
//| Calculate lot size for a nanpin level, scaling by NanpinLotMultiplier |
//| from the fixed base cachedLotSize (LotSize clamped at OnInit)    |
//+------------------------------------------------------------------+
double CalculateLotSize(int level)
{
    double lot = cachedLotSize * MathPow(NanpinLotMultiplier, level);

    double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
    double lotMin  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
    double lotMax  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

    lot = MathRound(lot / lotStep) * lotStep;
    return MathMax(lotMin, MathMin(lotMax, lot));
}

//+------------------------------------------------------------------+
//+------------------------------------------------------------------+
//| Open a market order for the next nanpin level of the basket      |
//+------------------------------------------------------------------+
bool OpenBasketOrder(int level)
{
    double lot = CalculateLotSize(level);
    string comment = StringFormat("Basket L%d", level);

    bool result = isBuy ? trade.Buy(lot, _Symbol, 0, 0, 0, comment)
                         : trade.Sell(lot, _Symbol, 0, 0, 0, comment);

    if(result)
        Print((isBuy ? "Buy" : "Sell"), " nanpin order opened: Level ", level, " Lot ", DoubleToString(lot, 2));
    else
        Print((isBuy ? "Buy" : "Sell"), " nanpin order failed: ", trade.ResultRetcode(), " - ", trade.ResultRetcodeDescription());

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

    if(EmailOnClose && closedCount > 0)
    {
        string dir = isBuy ? "Buy" : "Sell";
        string subject = StringFormat("%s: %s basket closed (%s pips)", _Symbol, dir, DoubleToString(pipsProfit, 1));
        string body = StringFormat("%s %s basket closed.\nPositions: %d\nLots: %s\nProfit: %s\nPips: %s\nTime: %s",
                                   _Symbol, dir, closedCount, DoubleToString(totalLots, 2),
                                   DoubleToString(profit, 2), DoubleToString(pipsProfit, 1),
                                   TimeToString(TimeCurrent(), TIME_DATE | TIME_MINUTES));
        if(!SendMail(subject, body))
            Print("SendMail failed: ", GetLastError(), " - check Tools > Options > Email settings");
    }
}
