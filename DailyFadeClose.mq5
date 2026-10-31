//+------------------------------------------------------------------+
//|                                              DailyFadeClose.mq5 |
//|        Close-only companion of DailyFadeBasket (one direction)   |
//+------------------------------------------------------------------+
#property copyright "Grid Trading EA"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

// Input Parameters
input group "=== Internal (do not edit) ==="
input string   EAIdentifier = "DailyFadeClose";  // EA identifier; a mismatched value (e.g. loaded from another EA's .set file) aborts init

enum ENUM_CLOSE_DIRECTION
{
    CLOSE_DIRECTION_BUY  = 0, // Buy
    CLOSE_DIRECTION_SELL = 1  // Sell
};

input group "=== Basic Settings ==="
input ENUM_CLOSE_DIRECTION Direction = CLOSE_DIRECTION_BUY; // Basket Direction to Manage
input int      MagicNumber = 8007;          // Magic Number (must match DailyFadeBasket's)
input int      BasketTakeProfitPips = 100;  // Basket Take Profit (pips, volume-weighted avg, 0 = disabled)
input int      BasketStopLossPips = 0;      // Basket Stop Loss (pips, volume-weighted avg, 0 = disabled)

input group "=== Time-Window Profit Close ==="
input int      ProfitCloseStartHour = 18;     // Profit Close Window Start Hour (server time, 0-23)
input int      ProfitCloseDurationHours = 4;  // Profit Close Window Duration (hours after Profit Close Start Hour; 0 = disabled)
input int      ProfitCloseTargetPips = 10;    // Profit Close Target (pips, volume-weighted avg; negative = close even at a loss)

// Global Variables
CTrade trade;
bool isBuy;
double pointValue;
int pipFactor;
bool profitCloseWindowEnabled;
int profitCloseStartMinutes;
int profitCloseEndMinutes;

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
{
    if(EAIdentifier != "DailyFadeClose")
    {
        Print("Error: This .set file belongs to \"", EAIdentifier, "\", not DailyFadeClose. Aborting.");
        return INIT_PARAMETERS_INCORRECT;
    }

    if(BasketTakeProfitPips < 0 || BasketStopLossPips < 0)
    {
        Print("Error: Basket take profit / stop loss must be non-negative");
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

    trade.SetExpertMagicNumber(MagicNumber);
    trade.SetDeviationInPoints(10);
    trade.SetTypeFilling(ORDER_FILLING_FOK);

    isBuy      = (Direction == CLOSE_DIRECTION_BUY);
    pointValue = _Point;
    int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
    pipFactor  = (digits == 3 || digits == 5) ? 10 : 100;

    profitCloseStartMinutes  = ProfitCloseStartHour * 60;
    profitCloseEndMinutes    = (profitCloseStartMinutes + ProfitCloseDurationHours * 60) % 1440;
    profitCloseWindowEnabled = (profitCloseStartMinutes != profitCloseEndMinutes);

    Print("=== DailyFadeClose EA Initialization ===");
    Print("Managing: ", (isBuy ? "buy" : "sell"), " basket  Magic: ", MagicNumber);
    Print("Basket TP: ", (BasketTakeProfitPips > 0 ? IntegerToString(BasketTakeProfitPips) + " pips" : "disabled"),
          "  Basket SL: ", (BasketStopLossPips > 0 ? IntegerToString(BasketStopLossPips) + " pips" : "disabled"));
    Print("Profit Close Window: ", (profitCloseWindowEnabled ?
          StringFormat("%02d:00-%02d:%02d (server time), closes the basket at %d+ pips", ProfitCloseStartHour,
          profitCloseEndMinutes / 60, profitCloseEndMinutes % 60, ProfitCloseTargetPips) :
          "disabled"));

    return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
    Print("DailyFadeClose EA Terminated");
}

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
    ulong  tickets[];
    double profit = 0;
    double pipsProfit = 0;
    int count = CollectBasket(tickets, profit, pipsProfit);
    if(count == 0) return;

    if((BasketTakeProfitPips > 0 && pipsProfit >= BasketTakeProfitPips) ||
       (BasketStopLossPips   > 0 && pipsProfit <= -BasketStopLossPips))
    {
        CloseBasket(tickets, profit, pipsProfit);
        return;
    }

    if(IsWithinProfitCloseWindow() && pipsProfit >= ProfitCloseTargetPips)
        CloseBasket(tickets, profit, pipsProfit);
}

//+------------------------------------------------------------------+
//| Scan positions of this symbol + magic + direction. Returns the    |
//| count, fills the tickets, the money profit (incl. swap) and the   |
//| volume-weighted average pips profit marked at the price a         |
//| position of this direction would close at (Bid for buy, Ask for  |
//| sell).                                                            |
//+------------------------------------------------------------------+
int CollectBasket(ulong &tickets[], double &profit, double &pipsProfit)
{
    int markPriceInt = (int)MathRound(SymbolInfoDouble(_Symbol, isBuy ? SYMBOL_BID : SYMBOL_ASK) / pointValue);
    double weightedSum = 0, totalVolume = 0;
    int count = 0;

    for(int i = PositionsTotal() - 1; i >= 0; i--)
    {
        ulong ticket = PositionGetTicket(i);
        if(ticket <= 0) continue;
        if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
        if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

        bool posIsBuy = ((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
        if(posIsBuy != isBuy) continue;

        double volume = PositionGetDouble(POSITION_VOLUME);
        int openPrice = (int)MathRound(PositionGetDouble(POSITION_PRICE_OPEN) / pointValue);

        profit += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
        weightedSum += (isBuy ? (markPriceInt - openPrice) : (openPrice - markPriceInt)) * volume;
        totalVolume += volume;

        ArrayResize(tickets, count + 1);
        tickets[count++] = ticket;
    }

    pipsProfit = totalVolume > 0 ? (weightedSum / totalVolume) / pipFactor : 0;
    return count;
}

//+------------------------------------------------------------------+
//| Check whether the current server time falls within the profit    |
//| close window (wraps past midnight if start > end); disabled when |
//| ProfitCloseDurationHours == 0                                     |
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
//| Close every position of the basket by ticket                      |
//+------------------------------------------------------------------+
void CloseBasket(const ulong &tickets[], double profit, double pipsProfit)
{
    double totalLots = 0;
    int    closedCount = 0;

    for(int i = 0; i < ArraySize(tickets); i++)
    {
        if(!PositionSelectByTicket(tickets[i])) continue;

        totalLots += PositionGetDouble(POSITION_VOLUME);
        if(trade.PositionClose(tickets[i])) closedCount++;
    }

    Print((isBuy ? "Buy" : "Sell"), " basket closed: ", closedCount, " position(s), ",
          DoubleToString(totalLots, 2), " lots, Profit ", DoubleToString(profit, 2),
          " (", DoubleToString(pipsProfit, 1), " pips)");
}
