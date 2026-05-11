//+------------------------------------------------------------------+
//|                                       GoatRiskManager.mq5        |
//|                              GOAT 1-Step Risk Manager EA          |
//|                                                                    |
//|  WHAT IT DOES:                                                     |
//|   - You click BUY/SELL on the EA panel; it auto-sizes the lot     |
//|     to risk exactly 0.5% based on your SL distance.               |
//|   - Auto-attaches SL & TP at min R:R 1.5.                         |
//|   - Tracks today's realized P&L; if it hits -$500, locks new      |
//|     orders for 1 hour (cut-loss cooldown).                        |
//|   - Caps open positions at 5.                                     |
//|   - Hard-stops EA & closes all positions if equity nears the      |
//|     4% daily DD floor or the 6% static max-loss floor.            |
//|   - Logs every closed trade to a CSV journal.                     |
//|                                                                    |
//|  WHAT IT DOES NOT DO:                                              |
//|   - Generate signals.                                              |
//|   - Decide when or what pair to trade.                             |
//|   - Scale lot sizes after losses (no Martingale — banned by GOAT).|
//|                                                                    |
//|  COMPLIANCE NOTES:                                                 |
//|   - No HFT, no Gold-arbitrage, no copy logic, no hedging.         |
//|   - Strategy = manual click. EA = enforcement only.               |
//|   - Use the same EA in evaluation AND funded (GOAT requires       |
//|     consistent style across phases).                              |
//+------------------------------------------------------------------+
#property copyright "Personal use — built for Nayan"
#property version   "1.00"
#property strict

#include <Trade/Trade.mqh>
#include <Trade/PositionInfo.mqh>
#include <Trade/SymbolInfo.mqh>

CTrade         trade;
CPositionInfo  pos;
CSymbolInfo    sym;

//==================================================================
// INPUTS
//==================================================================
input group "=== ACCOUNT MODEL ==="
input double InpAccountSize          = 100000.0;   // Initial account size ($)
input double InpRiskPctPerTrade      = 0.50;       // Risk per trade (% of initial)
input double InpProfitTargetPct      = 10.0;       // Profit target (%)
input double InpMaxLossPct           = 6.0;        // Static max overall loss (%)
input double InpDailyDDPct           = 4.0;        // Daily drawdown (%)

input group "=== RISK CONTROLS ==="
input double InpDailyCutLossUSD      = 500.0;      // Daily cut-loss → cooldown ($)
input int    InpCooldownMinutes      = 60;         // Cooldown after cut-loss (minutes)
input int    InpMaxOpenPositions     = 5;          // Max concurrent positions
input double InpMinRR                = 1.5;        // Minimum reward:risk ratio
input double InpDailyDDBufferUSD     = 200.0;      // Force-close if equity within $X of daily floor
input double InpMaxLossBufferUSD     = 500.0;      // Force-close if equity within $X of max-loss floor

input group "=== ORDER DEFAULTS ==="
input ENUM_TIMEFRAMES InpATRTimeframe = PERIOD_M30; // ATR timeframe (for default SL distance)
input int    InpATRPeriod            = 14;         // ATR period
input double InpATRMultSL            = 1.5;        // SL = ATR * this multiplier (if no manual SL)
input double InpDefaultRR            = 2.0;        // Default TP = SL distance * this R:R
input ulong  InpMagicNumber          = 770077;     // Magic number for this EA
input int    InpSlippagePoints       = 30;         // Max slippage (points)

input group "=== JOURNAL ==="
input bool   InpWriteCSVLog          = true;       // Write closed trades to CSV
input string InpCSVFilename          = "GoatJournal.csv";

//==================================================================
// STATE
//==================================================================
double   g_accountSize;
double   g_riskPerTrade;
double   g_profitTarget;
double   g_maxLossFloor;       // absolute equity floor ($)
double   g_dailyStartEquity;   // equity recorded at session start (for DD calc)
datetime g_dailyStartTime;
datetime g_cooldownUntil = 0;
double   g_todayRealizedPnL = 0.0;
bool     g_hardLocked = false; // true if a major breach was detected — won't open more orders
string   g_lockReason = "";

//==================================================================
// INIT
//==================================================================
int OnInit()
{
   g_accountSize    = InpAccountSize;
   g_riskPerTrade   = g_accountSize * (InpRiskPctPerTrade / 100.0);
   g_profitTarget   = g_accountSize * (InpProfitTargetPct / 100.0);
   g_maxLossFloor   = g_accountSize - (g_accountSize * (InpMaxLossPct / 100.0));

   trade.SetExpertMagicNumber(InpMagicNumber);
   trade.SetDeviationInPoints(InpSlippagePoints);
   trade.SetTypeFilling(ORDER_FILLING_FOK);

   ResetDailyAnchorIfNeeded();
   RecomputeTodayRealizedPnL();
   BuildPanel();

   PrintFormat("[GoatRM] Initialized · Account=%.2f · Risk/trade=%.2f · Floor=%.2f",
               g_accountSize, g_riskPerTrade, g_maxLossFloor);
   return(INIT_SUCCEEDED);
}

//==================================================================
// DEINIT
//==================================================================
void OnDeinit(const int reason)
{
   ObjectsDeleteAll(0, "GoatRM_");
   ChartRedraw();
}

//==================================================================
// TICK
//==================================================================
void OnTick()
{
   ResetDailyAnchorIfNeeded();
   RecomputeTodayRealizedPnL();
   CheckHardBreaches();
   UpdatePanel();
}

//==================================================================
// TRADE EVENT — refresh realized P&L when a position closes
//==================================================================
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest      &request,
                        const MqlTradeResult       &result)
{
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
   {
      RecomputeTodayRealizedPnL();
      // Trigger cooldown if today's realized P&L breaches the cut-loss
      if(g_todayRealizedPnL <= -InpDailyCutLossUSD && g_cooldownUntil <= TimeCurrent())
      {
         g_cooldownUntil = TimeCurrent() + InpCooldownMinutes * 60;
         PrintFormat("[GoatRM] CUT-LOSS HIT (today P&L=%.2f) · cooldown until %s",
                     g_todayRealizedPnL, TimeToString(g_cooldownUntil));
         Alert(StringFormat("Goat: cut-loss hit, cooldown %d min", InpCooldownMinutes));
      }
      // Optional: write CSV row for the closed deal
      if(InpWriteCSVLog) LogClosedDeal(trans.deal);
      UpdatePanel();
   }
}

//==================================================================
// CHART EVENT — handle button clicks
//==================================================================
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id != CHARTEVENT_OBJECT_CLICK) return;

   if(sparam == "GoatRM_BtnBuy")  { OnClickBuy();  ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
   if(sparam == "GoatRM_BtnSell") { OnClickSell(); ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
   if(sparam == "GoatRM_BtnClose"){ CloseAllPositions("manual"); ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
}

//==================================================================
// BUY / SELL HANDLERS
//==================================================================
void OnClickBuy()  { TryOpen(ORDER_TYPE_BUY);  }
void OnClickSell() { TryOpen(ORDER_TYPE_SELL); }

void TryOpen(ENUM_ORDER_TYPE type)
{
   string err;
   if(!CanOpenNewOrder(err))
   {
      Alert("Goat blocked order: " + err);
      Print("[GoatRM] Blocked: ", err);
      return;
   }

   sym.Name(_Symbol);
   sym.RefreshRates();

   double price = (type == ORDER_TYPE_BUY) ? sym.Ask() : sym.Bid();
   double slDistance = ComputeATRStopDistance();
   if(slDistance <= 0) { Alert("Goat: ATR returned invalid SL distance"); return; }

   double sl = (type == ORDER_TYPE_BUY) ? price - slDistance : price + slDistance;
   double tp = (type == ORDER_TYPE_BUY) ? price + slDistance * InpDefaultRR
                                        : price - slDistance * InpDefaultRR;

   double lots = ComputeLotSize(slDistance);
   if(lots <= 0) { Alert("Goat: computed lots = 0, abort"); return; }

   // Final R:R check (should be guaranteed by InpDefaultRR but verify)
   double rr = MathAbs(tp - price) / MathAbs(price - sl);
   if(rr < InpMinRR) { Alert(StringFormat("Goat: R:R %.2f below min %.2f", rr, InpMinRR)); return; }

   string comment = StringFormat("GoatRM_%.2fpct_RR%.2f", InpRiskPctPerTrade, rr);
   bool ok = (type == ORDER_TYPE_BUY)
             ? trade.Buy(lots, _Symbol, price, sl, tp, comment)
             : trade.Sell(lots, _Symbol, price, sl, tp, comment);

   if(!ok)
      PrintFormat("[GoatRM] Order failed: %d · %s", trade.ResultRetcode(), trade.ResultRetcodeDescription());
   else
      PrintFormat("[GoatRM] %s %.2f lots @ %.5f · SL=%.5f · TP=%.5f · risk≈%.2f",
                  EnumToString(type), lots, price, sl, tp, g_riskPerTrade);
}

//==================================================================
// CAN OPEN A NEW ORDER?
//==================================================================
bool CanOpenNewOrder(string &reason)
{
   if(g_hardLocked)
   {
      reason = "Hard lock active: " + g_lockReason;
      return false;
   }
   if(TimeCurrent() < g_cooldownUntil)
   {
      int rem = (int)((g_cooldownUntil - TimeCurrent()) / 60);
      reason = StringFormat("Cooldown active · %d min left", rem);
      return false;
   }
   if(CountOurPositions() >= InpMaxOpenPositions)
   {
      reason = StringFormat("Max %d open positions reached", InpMaxOpenPositions);
      return false;
   }
   if(AccountInfoDouble(ACCOUNT_EQUITY) >= g_accountSize + g_profitTarget)
   {
      reason = "Profit target hit · stop trading";
      return false;
   }
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity <= g_maxLossFloor + InpMaxLossBufferUSD)
   {
      reason = "Equity within max-loss buffer · trading paused";
      return false;
   }
   double dailyFloor = g_dailyStartEquity - (g_accountSize * InpDailyDDPct / 100.0);
   if(equity <= dailyFloor + InpDailyDDBufferUSD)
   {
      reason = "Equity within daily-DD buffer · trading paused";
      return false;
   }
   return true;
}

//==================================================================
// LOT SIZE — risk = lots * (slDistance/tickSize) * tickValue
//==================================================================
double ComputeLotSize(double slDistance)
{
   sym.Name(_Symbol);
   sym.RefreshRates();

   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double minLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double lotStep   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(tickSize <= 0 || tickValue <= 0) return 0;

   double riskPerLot = (slDistance / tickSize) * tickValue;
   if(riskPerLot <= 0) return 0;

   double lots = g_riskPerTrade / riskPerLot;
   lots = MathFloor(lots / lotStep) * lotStep;
   lots = MathMax(minLot, MathMin(maxLot, lots));
   return NormalizeDouble(lots, 2);
}

//==================================================================
// ATR-BASED STOP DISTANCE
//==================================================================
double ComputeATRStopDistance()
{
   int handle = iATR(_Symbol, InpATRTimeframe, InpATRPeriod);
   if(handle == INVALID_HANDLE) return 0;
   double buf[];
   if(CopyBuffer(handle, 0, 0, 1, buf) <= 0) { IndicatorRelease(handle); return 0; }
   double dist = buf[0] * InpATRMultSL;
   IndicatorRelease(handle);
   return dist;
}

//==================================================================
// COUNT POSITIONS BELONGING TO THIS EA
//==================================================================
int CountOurPositions()
{
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(pos.SelectByIndex(i))
         if(pos.Magic() == InpMagicNumber) n++;
   return n;
}

//==================================================================
// HARD BREACH GUARD — close everything & lock if approaching floors
//==================================================================
void CheckHardBreaches()
{
   if(g_hardLocked) return;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(equity <= g_maxLossFloor + 50.0)
   {
      g_hardLocked = true;
      g_lockReason = "Max-loss floor near-breach — emergency close";
      CloseAllPositions(g_lockReason);
      Alert("Goat: " + g_lockReason);
   }
   double dailyFloor = g_dailyStartEquity - (g_accountSize * InpDailyDDPct / 100.0);
   if(equity <= dailyFloor + 50.0)
   {
      g_hardLocked = true;
      g_lockReason = "Daily DD near-breach — emergency close";
      CloseAllPositions(g_lockReason);
      Alert("Goat: " + g_lockReason);
   }
}

//==================================================================
// CLOSE ALL POSITIONS BELONGING TO THIS EA
//==================================================================
void CloseAllPositions(string reason)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!pos.SelectByIndex(i)) continue;
      if(pos.Magic() != InpMagicNumber) continue;
      trade.PositionClose(pos.Ticket());
   }
   PrintFormat("[GoatRM] CloseAll · %s", reason);
}

//==================================================================
// DAILY ANCHOR — captures equity at start of trading day
//==================================================================
void ResetDailyAnchorIfNeeded()
{
   MqlDateTime now;
   TimeToStruct(TimeCurrent(), now);
   MqlDateTime anchor;
   TimeToStruct(g_dailyStartTime, anchor);

   if(g_dailyStartTime == 0 || now.day != anchor.day || now.mon != anchor.mon || now.year != anchor.year)
   {
      g_dailyStartTime  = TimeCurrent();
      g_dailyStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      g_todayRealizedPnL = 0.0;
      // Cooldown does NOT reset across days — it expires by clock
      PrintFormat("[GoatRM] New day · anchor equity=%.2f", g_dailyStartEquity);
   }
}

//==================================================================
// REALIZED P&L FOR TODAY (from history)
//==================================================================
void RecomputeTodayRealizedPnL()
{
   datetime dayStart = StartOfDay(TimeCurrent());
   if(!HistorySelect(dayStart, TimeCurrent() + 1)) { g_todayRealizedPnL = 0; return; }

   double sum = 0.0;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
   {
      ulong ticket = HistoryDealGetTicket(i);
      if(ticket == 0) continue;
      long magic = HistoryDealGetInteger(ticket, DEAL_MAGIC);
      if(magic != (long)InpMagicNumber) continue;
      double profit = HistoryDealGetDouble(ticket, DEAL_PROFIT);
      double swap   = HistoryDealGetDouble(ticket, DEAL_SWAP);
      double comm   = HistoryDealGetDouble(ticket, DEAL_COMMISSION);
      sum += profit + swap + comm;
   }
   g_todayRealizedPnL = sum;
}

datetime StartOfDay(datetime t)
{
   MqlDateTime s; TimeToStruct(t, s);
   s.hour = 0; s.min = 0; s.sec = 0;
   return StructToTime(s);
}

//==================================================================
// CSV JOURNAL
//==================================================================
void LogClosedDeal(ulong dealTicket)
{
   if(!HistoryDealSelect(dealTicket)) return;
   long magic = HistoryDealGetInteger(dealTicket, DEAL_MAGIC);
   if(magic != (long)InpMagicNumber) return;
   long entry = HistoryDealGetInteger(dealTicket, DEAL_ENTRY);
   if(entry != DEAL_ENTRY_OUT) return; // only log closing deals

   int handle = FileOpen(InpCSVFilename, FILE_READ|FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_COMMON, ',');
   if(handle == INVALID_HANDLE) return;
   FileSeek(handle, 0, SEEK_END);
   if(FileTell(handle) == 0)
      FileWrite(handle, "time","symbol","type","volume","price","profit","swap","commission","comment");

   FileWrite(handle,
      TimeToString((datetime)HistoryDealGetInteger(dealTicket, DEAL_TIME), TIME_DATE|TIME_MINUTES),
      HistoryDealGetString(dealTicket, DEAL_SYMBOL),
      EnumToString((ENUM_DEAL_TYPE)HistoryDealGetInteger(dealTicket, DEAL_TYPE)),
      DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_VOLUME), 2),
      DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_PRICE), _Digits),
      DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_PROFIT), 2),
      DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_SWAP), 2),
      DoubleToString(HistoryDealGetDouble(dealTicket, DEAL_COMMISSION), 2),
      HistoryDealGetString(dealTicket, DEAL_COMMENT)
   );
   FileClose(handle);
}

//==================================================================
// PANEL — minimal HUD on the chart
//==================================================================
void BuildPanel()
{
   CreateLabel("GoatRM_Title", 12, 18,  "GOAT 1-STEP · RISK MANAGER", clrGold, 11, "Consolas");
   CreateLabel("GoatRM_L1",    12, 38,  "—", clrWhiteSmoke, 9, "Consolas");
   CreateLabel("GoatRM_L2",    12, 54,  "—", clrWhiteSmoke, 9, "Consolas");
   CreateLabel("GoatRM_L3",    12, 70,  "—", clrWhiteSmoke, 9, "Consolas");
   CreateLabel("GoatRM_L4",    12, 86,  "—", clrWhiteSmoke, 9, "Consolas");
   CreateLabel("GoatRM_L5",    12, 102, "—", clrWhiteSmoke, 9, "Consolas");
   CreateLabel("GoatRM_L6",    12, 118, "—", clrWhiteSmoke, 9, "Consolas");

   CreateButton("GoatRM_BtnBuy",   12,  142, 80, 28, "BUY",   clrSeaGreen,  clrWhite);
   CreateButton("GoatRM_BtnSell",  98,  142, 80, 28, "SELL",  clrFireBrick, clrWhite);
   CreateButton("GoatRM_BtnClose", 12,  176, 166, 24, "CLOSE ALL", clrDimGray, clrWhite);
}

void UpdatePanel()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double balance= AccountInfoDouble(ACCOUNT_BALANCE);
   double dailyFloor = g_dailyStartEquity - (g_accountSize * InpDailyDDPct / 100.0);

   ObjectSetString(0, "GoatRM_L1", OBJPROP_TEXT, StringFormat("Equity:  %.2f   Bal: %.2f", equity, balance));
   ObjectSetString(0, "GoatRM_L2", OBJPROP_TEXT, StringFormat("Today P&L: %.2f   (cut at -%.0f)", g_todayRealizedPnL, InpDailyCutLossUSD));
   ObjectSetString(0, "GoatRM_L3", OBJPROP_TEXT, StringFormat("Max-loss floor: %.2f  (buf %.2f)", g_maxLossFloor, equity - g_maxLossFloor));
   ObjectSetString(0, "GoatRM_L4", OBJPROP_TEXT, StringFormat("Daily floor:    %.2f  (buf %.2f)", dailyFloor, equity - dailyFloor));
   ObjectSetString(0, "GoatRM_L5", OBJPROP_TEXT, StringFormat("Open: %d/%d   Risk/trade: %.2f", CountOurPositions(), InpMaxOpenPositions, g_riskPerTrade));

   string status;
   if(g_hardLocked) status = "LOCKED · " + g_lockReason;
   else if(TimeCurrent() < g_cooldownUntil)
   {
      int rem = (int)((g_cooldownUntil - TimeCurrent())/60);
      status = StringFormat("COOLDOWN · %d min", rem);
   }
   else status = "ACTIVE";
   ObjectSetString(0, "GoatRM_L6", OBJPROP_TEXT, "Status: " + status);

   ChartRedraw();
}

void CreateLabel(string name, int x, int y, string text, color clr, int size, string font)
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, size);
      ObjectSetString(0,  name, OBJPROP_FONT, font);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   }
   ObjectSetString(0,  name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
}

void CreateButton(string name, int x, int y, int w, int h, string text, color bg, color fg)
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_BUTTON, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
      ObjectSetInteger(0, name, OBJPROP_XSIZE, w);
      ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 10);
      ObjectSetString(0,  name, OBJPROP_FONT, "Consolas");
      ObjectSetInteger(0, name, OBJPROP_BGCOLOR, bg);
      ObjectSetInteger(0, name, OBJPROP_COLOR, fg);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   }
   ObjectSetString(0, name, OBJPROP_TEXT, text);
}
//+------------------------------------------------------------------+
