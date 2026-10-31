//+------------------------------------------------------------------+
//|                                           DailyBreakoutAlert.mq5 |
//|      Daily Breakout Entry Alert (no trading, email only)         |
//+------------------------------------------------------------------+
#property copyright "Grid Trading EA"
#property version   "1.00"
#property strict

// Input Parameters
input group "=== Internal (do not edit) ==="
input string   EAIdentifier = "DailyBreakoutAlert";  // EA identifier; a mismatched value (e.g. loaded from another EA's .set file) aborts init

input group "=== Reference Price Entry ==="
input int      ReferenceHour = 1;                 // Reference Hour (server time, 0-23): starting from this hour, the running lowest (buy) / highest (sell) price becomes the entry reference

input group "=== Buy Alert Settings ==="
input bool     BuyAlertEnabled = true;      // Enable Buy-Side Alert
input int      BuyEntryDistancePips = 100;  // Buy Entry Distance Above Reference Price (pips, 0 = at/above reference price; negative = allow below reference price)
input int      BuyResetDistancePips = 20;   // Buy Re-Arm Distance Below Trigger Price Required Before the Next Alert (pips)

input group "=== Sell Alert Settings ==="
input bool     SellAlertEnabled = true;     // Enable Sell-Side Alert
input int      SellEntryDistancePips = 100; // Sell Entry Distance Below Reference Price (pips, 0 = at/below reference price; negative = allow above reference price)
input int      SellResetDistancePips = 20;  // Sell Re-Arm Distance Above Trigger Price Required Before the Next Alert (pips)

// Global Variables
double pointValue;
int symbolDigits;
int pipFactor;
int buyEntryDistancePrice;
int sellEntryDistancePrice;
int buyResetDistancePrice;
int sellResetDistancePrice;

// Reference price state - same running-extreme tracking as
// DailyBreakoutBasket.mq5: buyReferencePriceInt is the lowest price seen
// since the ReferenceHour window started, sellReferencePriceInt the
// highest. Runs on an H1 chart (enforced in OnInit), so one new
// PERIOD_CURRENT bar equals one new hour.
datetime lastBarTime = 0;
bool referenceReady = false;
int  buyReferencePriceInt = 0;
int  sellReferencePriceInt = 0;

// Armed/disarmed latch per side, with hysteresis against the trigger price
// whipsawing an alert back and forth: an email is sent only while the side is
// armed and its entry condition is met, which immediately disarms it. It only
// re-arms once price has retreated BuyResetDistancePips/SellResetDistancePips
// back past the trigger price (not merely back below/above it), so a small
// bounce around the trigger doesn't cause repeat alerts.
bool buyArmed = true;
bool sellArmed = true;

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
    if(EAIdentifier != "DailyBreakoutAlert")
    {
        Print("Error: This .set file belongs to \"", EAIdentifier, "\", not DailyBreakoutAlert. Aborting.");
        return INIT_PARAMETERS_INCORRECT;
    }

    pointValue    = _Point;
    symbolDigits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
    pipFactor     = (symbolDigits == 3 || symbolDigits == 5) ? 10 : 100;
    buyEntryDistancePrice  = PipsToInt(BuyEntryDistancePips);
    sellEntryDistancePrice = PipsToInt(SellEntryDistancePips);
    buyResetDistancePrice  = PipsToInt(BuyResetDistancePips);
    sellResetDistancePrice = PipsToInt(SellResetDistancePips);

    Print("=== DailyBreakoutAlert EA Initialization ===");
    Print("No trading - this EA only sends an email when DailyBreakoutBasket's level-0 entry condition would be met");
    Print("Entry Trigger: from ", ReferenceHour, ":00 (server time) track the running lowest price for the buy reference ",
          "and the running highest price for the sell reference, ",
          "then alert once price has moved ", BuyEntryDistancePips,
          " pips above the running low (buy) or ", SellEntryDistancePips,
          " pips below the running high (sell); after an alert, that side re-arms only once price retreats ",
          BuyResetDistancePips, "/", SellResetDistancePips, " pips back past its trigger price");
    Print("Buy Alert: ", (BuyAlertEnabled ? "enabled" : "disabled"), " Re-Arm Distance: ", BuyResetDistancePips, " pips");
    Print("Sell Alert: ", (SellAlertEnabled ? "enabled" : "disabled"), " Re-Arm Distance: ", SellResetDistancePips, " pips");
    Print("Note: requires 'Allow sending emails' + SMTP settings configured under Tools > Options > Email");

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

    if(BuyResetDistancePips < 0 || SellResetDistancePips < 0)
    {
        Print("Error: Re-arm distance values must be non-negative");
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
    Print("DailyBreakoutAlert EA Terminated");
}

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
    UpdateReference();

    CheckEntryAlert(true);
    CheckEntryAlert(false);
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
//| (Re)seed buyReferencePriceInt/sellReferencePriceInt from the low/ |
//| high of the bar range [0, shift] (shift 0 = just the current bar, |
//| used on a daily window reset; a larger shift scans back to the    |
//| most recent ReferenceHour bar, used for first-run catch-up).      |
//| Leaves the previous values untouched if that history isn't        |
//| available yet (referenceReady stays false until the first         |
//| successful capture, so callers keep retrying).                    |
//+------------------------------------------------------------------+
void CaptureReference(int shift)
{
    double lowest  = iLow(_Symbol, PERIOD_CURRENT, shift);
    double highest = iHigh(_Symbol, PERIOD_CURRENT, shift);
    if(lowest <= 0 || highest <= 0) return;

    for(int i = shift - 1; i >= 0; i--)
    {
        double l = iLow(_Symbol, PERIOD_CURRENT, i);
        double h = iHigh(_Symbol, PERIOD_CURRENT, i);
        if(l > 0 && l < lowest)  lowest  = l;
        if(h > 0 && h > highest) highest = h;
    }

    buyReferencePriceInt  = PriceToInt(lowest);
    sellReferencePriceInt = PriceToInt(highest);
    referenceReady = true;

    Print("Reference window (re)started at ", TimeToString(iTime(_Symbol, PERIOD_CURRENT, shift), TIME_DATE | TIME_MINUTES));
    Print("Reference low so far: ", DoubleToString(buyReferencePriceInt * pointValue, symbolDigits),
          "  Reference high so far: ", DoubleToString(sellReferencePriceInt * pointValue, symbolDigits));
}

//+------------------------------------------------------------------+
//| Keep buyReferencePriceInt/sellReferencePriceInt up to date. On    |
//| first run it immediately catches up with the low/high since the   |
//| most recent ReferenceHour bar. A new bar whose hour equals         |
//| ReferenceHour resets the window (re-seeds both extremes from just  |
//| that bar). Every other tick only ever tightens both running        |
//| extremes using the current (possibly still-forming) bar's low/high,|
//| so an intrabar wick is picked up immediately rather than waiting   |
//| for the bar to close.                                              |
//+------------------------------------------------------------------+
void UpdateReference()
{
    datetime barTime = iTime(_Symbol, PERIOD_CURRENT, 0);
    bool newBar = (barTime != lastBarTime);

    if(!referenceReady)
    {
        lastBarTime = barTime;
        CaptureReference(GetLastReferenceShift());
        return;
    }

    if(newBar)
    {
        lastBarTime = barTime;
        if(GetHour(barTime) == ReferenceHour)
        {
            CaptureReference(0);
            return;
        }
    }

    int barLowInt  = PriceToInt(iLow(_Symbol, PERIOD_CURRENT, 0));
    int barHighInt = PriceToInt(iHigh(_Symbol, PERIOD_CURRENT, 0));
    if(barLowInt  > 0 && barLowInt  < buyReferencePriceInt)  buyReferencePriceInt  = barLowInt;
    if(barHighInt > 0 && barHighInt > sellReferencePriceInt) sellReferencePriceInt = barHighInt;
}

//+------------------------------------------------------------------+
//| Trigger price for a side's level-0 entry: BuyEntryDistancePips    |
//| above (buy) the running lowest price / SellEntryDistancePips      |
//| below (sell) the running highest price since ReferenceHour - a    |
//| distance of 0 is the running extreme itself. A negative distance  |
//| moves the trigger closer to (or past) the extreme.                 |
//+------------------------------------------------------------------+
int GetTriggerPriceInt(bool isBuy)
{
    int distancePrice = isBuy ? buyEntryDistancePrice : sellEntryDistancePrice;
    return isBuy ? (buyReferencePriceInt + distancePrice) : (sellReferencePriceInt - distancePrice);
}

//+------------------------------------------------------------------+
//| Trend entry-distance gate, identical to DailyBreakoutBasket.mq5's |
//| HasReachedEntryDistance(): has price reached (buy: at/above,       |
//| sell: at/below) the trigger price returned by GetTriggerPriceInt() |
//+------------------------------------------------------------------+
bool HasReachedEntryDistance(bool isBuy, int currentPriceInt)
{
    if(!referenceReady) return false;

    int triggerPriceInt = GetTriggerPriceInt(isBuy);
    return isBuy ? (currentPriceInt >= triggerPriceInt) : (currentPriceInt <= triggerPriceInt);
}

//+------------------------------------------------------------------+
//| Evaluate one side's full level-0 entry condition - the same gates |
//| DailyBreakoutBasket.mq5's ManageBasket() checks before opening a   |
//| basket (reference ready, entry distance) - and email-alert while   |
//| that side is armed. Alerting immediately disarms the side;         |
//| BuyResetDistancePips/SellResetDistancePips then requires price to  |
//| retreat that many pips back past the trigger price (hysteresis)    |
//| before it re-arms, so a small bounce around the trigger doesn't    |
//| cause repeat alerts.                                                |
//+------------------------------------------------------------------+
void CheckEntryAlert(bool isBuy)
{
    bool enabled = isBuy ? BuyAlertEnabled : SellAlertEnabled;
    if(!enabled)
    {
        if(isBuy) buyArmed = true; else sellArmed = true;
        return;
    }

    if(!referenceReady) return;

    int currentPriceInt = isBuy ? PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_ASK))
                                 : PriceToInt(SymbolInfoDouble(_Symbol, SYMBOL_BID));

    bool armed = isBuy ? buyArmed : sellArmed;

    if(armed && HasReachedEntryDistance(isBuy, currentPriceInt))
    {
        SendEntryAlert(isBuy, currentPriceInt);
        armed = false;
    }
    else if(!armed)
    {
        int triggerPriceInt = GetTriggerPriceInt(isBuy);
        int resetDistancePrice = isBuy ? buyResetDistancePrice : sellResetDistancePrice;
        bool retreated = isBuy ? (currentPriceInt <= triggerPriceInt - resetDistancePrice)
                                : (currentPriceInt >= triggerPriceInt + resetDistancePrice);
        if(retreated) armed = true;
    }

    if(isBuy) buyArmed = armed; else sellArmed = armed;
}

//+------------------------------------------------------------------+
//| Email the entry alert via SendMail() - requires "Allow sending    |
//| emails" and SMTP settings configured under Tools > Options > Email|
//+------------------------------------------------------------------+
void SendEntryAlert(bool isBuy, int currentPriceInt)
{
    int referencePriceInt = isBuy ? buyReferencePriceInt : sellReferencePriceInt;

    string subject = StringFormat("%s: %s breakout entry condition met", _Symbol, isBuy ? "Buy" : "Sell");
    string body = StringFormat(
        "%s %s level-0 entry condition met.\nCurrent price: %s\nReference (%s): %s\nTime: %s",
        _Symbol, isBuy ? "Buy" : "Sell",
        DoubleToString(currentPriceInt * pointValue, symbolDigits),
        isBuy ? "running low" : "running high",
        DoubleToString(referencePriceInt * pointValue, symbolDigits),
        TimeToString(TimeCurrent(), TIME_DATE | TIME_MINUTES));

    if(SendMail(subject, body))
        Print("Entry alert emailed: ", subject);
    else
        Print("SendMail failed: ", GetLastError(), " - check Tools > Options > Email settings");
}
