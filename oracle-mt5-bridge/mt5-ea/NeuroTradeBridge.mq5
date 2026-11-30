//+------------------------------------------------------------------+
//|                                            NeuroTradeBridge.mq5  |
//|     Localhost HTTP Bridge EA for Oracle E2.1.Micro + NEUROTRADE  |
//+------------------------------------------------------------------+
#property copyright "NEUROTRADE"
#property version   "1.43"
#property strict

#include <Trade\Trade.mqh>

input string InpRelayUrl          = "http://127.0.0.1:8787";
input string InpBridgeSecret      = "";
input int    InpPollMs            = 1000;
input ulong  InpMagic             = 202611;
input string InpGoldSym           = "XAUUSD";
input string InpBtcSym            = "BTCUSD";
input bool   InpAllowLiveTrading  = false;   // Keep false while testing on Demo
input double InpMaxLotGold        = 0.10;
input double InpMaxLotBtc         = 0.20;
input int    InpMaxOpenPositions  = 3;
input int    InpDeviationPts      = 35;

CTrade trade;
string g_seenCmdIds[32];
int    g_seenIdx = 0;
int    g_lastPollHttpErr = 0;
uint   g_lastPollErrLogMs = 0;

bool WasCmdProcessed(const string cmdId) {
   if(cmdId == "") return false;
   for(int i = 0; i < 32; i++) {
      if(g_seenCmdIds[i] == cmdId) return true;
   }
   return false;
}

void MarkCmdProcessed(const string cmdId) {
   if(cmdId == "") return;
   g_seenCmdIds[g_seenIdx % 32] = cmdId;
   g_seenIdx++;
}

string JsonEscape(const string s) {
   string out = s;
   StringReplace(out, "\\", "\\\\");
   StringReplace(out, "\"", "\\\"");
   StringReplace(out, "\r", " ");
   StringReplace(out, "\n", " ");
   return out;
}

string GetJsonStr(const string obj, const string key) {
   string pat = "\"" + key + "\":\"";
   int p = StringFind(obj, pat);
   if(p < 0) return "";
   int start = p + StringLen(pat);
   int end = StringFind(obj, "\"", start);
   if(end < 0) return "";
   return StringSubstr(obj, start, end - start);
}

double GetJsonNum(const string obj, const string key) {
   string pat = "\"" + key + "\":";
   int p = StringFind(obj, pat);
   if(p < 0) return 0.0;
   int start = p + StringLen(pat);
   if(StringSubstr(obj, start, 1) == "\"") start++;
   int i = start;
   int len = StringLen(obj);
   while(i < len) {
      ushort ch = StringGetCharacter(obj, i);
      bool ok = (ch >= '0' && ch <= '9') || ch == '.' || ch == '-';
      if(!ok) break;
      i++;
   }
   if(i <= start) return 0.0;
   return StringToDouble(StringSubstr(obj, start, i - start));
}

double GetMaxLotForSymbol(const string sym) {
   string up = sym;
   StringToUpper(up);
   string btcUp = InpBtcSym;
   StringToUpper(btcUp);
   if((btcUp != "" && up == btcUp) || StringFind(up, "BTC") >= 0) return InpMaxLotBtc;
   return InpMaxLotGold;
}

double NormalizeLots(const string sym, const double lots) {
   double capLot = GetMaxLotForSymbol(sym);
   double minV = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   if(minV <= 0) minV = 0.01;
   double symMax = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   if(symMax <= 0) symMax = capLot;
   double maxV = MathMin(symMax, capLot);
   double step = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   if(step <= 0) step = 0.01;
   double clamped = MathMax(minV, MathMin(maxV, lots));
   double stepped = MathFloor((clamped + step * 0.5) / step) * step;
   return NormalizeDouble(stepped, 2);
}

double NormalizePriceToTick(const string sym, const double px) {
   if(px <= 0.0) return 0.0;
   int digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   double tick = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_SIZE);
   if(tick > 0.0) {
      return NormalizeDouble(MathRound(px / tick) * tick, digits);
   }
   return NormalizeDouble(px, digits);
}

bool HasLiveTick(const string sym, double &bidOut, double &askOut) {
   bidOut = 0.0;
   askOut = 0.0;
   if(sym == "" || !SymbolInfoInteger(sym, SYMBOL_EXIST)) return false;
   SymbolSelect(sym, true);
   MqlTick tk;
   if(SymbolInfoTick(sym, tk) && tk.bid > 0.0 && tk.ask > 0.0) {
      bidOut = tk.bid;
      askOut = tk.ask;
      return true;
   }
   double b = SymbolInfoDouble(sym, SYMBOL_BID);
   double a = SymbolInfoDouble(sym, SYMBOL_ASK);
   if(b > 0.0 && a > 0.0) {
      bidOut = b;
      askOut = a;
      return true;
   }
   return false;
}

bool EnsureLiveQuote(const string sym, double &bidOut, double &askOut) {
   if(HasLiveTick(sym, bidOut, askOut)) return true;
   if(sym == "" || !SymbolInfoInteger(sym, SYMBOL_EXIST)) return false;
   for(int attempt = 0; attempt < 5; attempt++) {
      Sleep(100);
      if(HasLiveTick(sym, bidOut, askOut)) return true;
   }
   return false;
}

bool IsTradeableSymbolMatch(const string cand, const bool isGold, const bool isBtc) {
   if(cand == "") return false;
   long tradeMode = SymbolInfoInteger(cand, SYMBOL_TRADE_MODE);
   if(tradeMode == SYMBOL_TRADE_MODE_DISABLED || tradeMode == SYMBOL_TRADE_MODE_CLOSEONLY) return false;
   string up = cand;
   StringToUpper(up);
   if(isBtc) {
      return (StringFind(up, "BTC") >= 0 && StringFind(up, "USD") >= 0);
   }
   if(isGold) {
      if(up == "GOLD" || StringFind(up, "GOLD") == 0) return true;
      return (StringFind(up, "XAU") >= 0 && StringFind(up, "USD") >= 0 && StringFind(up, "XAUT") < 0);
   }
   return false;
}

string ResolveBrokerSymbol(const string requestedSym, const bool waitTick = false) {
   string req = requestedSym;
   StringTrimLeft(req);
   StringTrimRight(req);
   if(req == "") return "";

   string up = req;
   StringToUpper(up);
   bool isBtc = (StringFind(up, "BTC") >= 0);
   bool isGold = (!isBtc) && (StringFind(up, "XAU") >= 0 || StringFind(up, "GOLD") >= 0);

   double b = 0.0, a = 0.0;
   if(SymbolInfoInteger(req, SYMBOL_EXIST)) {
      long tm = SymbolInfoInteger(req, SYMBOL_TRADE_MODE);
      if(tm != SYMBOL_TRADE_MODE_DISABLED && tm != SYMBOL_TRADE_MODE_CLOSEONLY) {
         bool okTick = waitTick ? EnsureLiveQuote(req, b, a) : HasLiveTick(req, b, a);
         if(okTick) return req;
      }
   }

   string cfgDefault = isBtc ? InpBtcSym : (isGold ? InpGoldSym : "");
   if(cfgDefault != "" && cfgDefault != req && SymbolInfoInteger(cfgDefault, SYMBOL_EXIST)) {
      long tm = SymbolInfoInteger(cfgDefault, SYMBOL_TRADE_MODE);
      if(tm != SYMBOL_TRADE_MODE_DISABLED && tm != SYMBOL_TRADE_MODE_CLOSEONLY) {
         bool okCfg = waitTick ? EnsureLiveQuote(cfgDefault, b, a) : HasLiveTick(cfgDefault, b, a);
         if(okCfg) return cfgDefault;
      }
   }

   if(isGold || isBtc) {
      int maxPass = waitTick ? 2 : 1;
      for(int pass = 0; pass < maxPass; pass++) {
         bool watchOnly = (pass == 0);
         int total = SymbolsTotal(watchOnly);
         for(int i = 0; i < total; i++) {
            string cand = SymbolName(i, watchOnly);
            if(IsTradeableSymbolMatch(cand, isGold, isBtc) && HasLiveTick(cand, b, a)) {
               return cand;
            }
         }
      }
      if(waitTick) {
         int allTot = SymbolsTotal(false);
         for(int k = 0; k < allTot; k++) {
            string cand2 = SymbolName(k, false);
            if(IsTradeableSymbolMatch(cand2, isGold, isBtc) && EnsureLiveQuote(cand2, b, a)) {
               return cand2;
            }
         }
      }
   }
   return req;
}

string ValidateStopsLevel(const string sym, const bool isBuy, const double sl, const double tp, const bool waitTick = false) {
   double bid = 0.0, ask = 0.0;
   bool gotQ = waitTick ? EnsureLiveQuote(sym, bid, ask) : HasLiveTick(sym, bid, ask);
   if(!gotQ || bid <= 0.0 || ask <= 0.0) {
      if(!SymbolInfoInteger(sym, SYMBOL_EXIST)) return "Broker symbol '" + sym + "' not found (set MTrading Gold Symbol to XAUUSD)";
      long tm = SymbolInfoInteger(sym, SYMBOL_TRADE_MODE);
      if(tm == SYMBOL_TRADE_MODE_DISABLED || tm == SYMBOL_TRADE_MODE_CLOSEONLY) return "Trading disabled for '" + sym + "' (check broker suffix e.g. XAUUSD)";
      return "No live broker quote for '" + sym + "' (check MT5 Market Watch or market hours)";
   }
   long stopsPts = SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL);
   double point = SymbolInfoDouble(sym, SYMBOL_POINT);
   double minDist = (stopsPts > 0 && point > 0.0) ? (stopsPts * point) : 0.0;
   if(isBuy) {
      if(sl > 0.0 && sl >= bid) return "BUY SL must be below Bid";
      if(tp > 0.0 && tp <= ask) return "BUY TP must be above Ask";
      if(minDist > 0.0) {
         if(sl > 0.0 && (bid - sl) < minDist) return StringFormat("BUY SL inside StopsLevel (%I64d pts)", stopsPts);
         if(tp > 0.0 && (tp - ask) < minDist) return StringFormat("BUY TP inside StopsLevel (%I64d pts)", stopsPts);
      }
   } else {
      if(sl > 0.0 && sl <= ask) return "SELL SL must be above Ask";
      if(tp > 0.0 && tp >= bid) return "SELL TP must be below Bid";
      if(minDist > 0.0) {
         if(sl > 0.0 && (sl - ask) < minDist) return StringFormat("SELL SL inside StopsLevel (%I64d pts)", stopsPts);
         if(tp > 0.0 && (bid - tp) < minDist) return StringFormat("SELL TP inside StopsLevel (%I64d pts)", stopsPts);
      }
   }
   return "";
}

void SendAck(const string cmdId, const string status, const ulong ticket, const double fillPrice, const string msg) {
   string json = StringFormat(
      "{\"cmdId\":\"%s\",\"status\":\"%s\",\"ticket\":%I64u,\"fillPrice\":%.5f,\"message\":\"%s\"}",
      JsonEscape(cmdId), JsonEscape(status), ticket, fillPrice, JsonEscape(msg)
   );
   uchar data[];
   uchar result[];
   string respHeaders;
   StringToCharArray(json, data, 0, WHOLE_ARRAY, CP_UTF8);
   ArrayResize(data, ArraySize(data) - 1);
   string hdrs = "Content-Type: application/json\r\nX-Bridge-Secret: " + InpBridgeSecret + "\r\n";
   ResetLastError();
   int ackStatus = WebRequest("POST", InpRelayUrl + "/ea/ack", hdrs, 3000, data, result, respHeaders);
   if(ackStatus < 200 || ackStatus >= 300) {
      PrintFormat("[NeuroTradeBridge] Ack HTTP %d (err %d) cmdId=%s status=%s", ackStatus, GetLastError(), cmdId, status);
   }
}

void ExecuteCommandObj(const string obj) {
   string cmdId = GetJsonStr(obj, "cmdId");
   string action = GetJsonStr(obj, "action");
   string sym = GetJsonStr(obj, "symbol");
   double vol = GetJsonNum(obj, "volume");
   ulong ticket = (ulong)GetJsonNum(obj, "ticket");
   double sl = GetJsonNum(obj, "sl");
   double tp = GetJsonNum(obj, "tp");
   string comment = GetJsonStr(obj, "comment");
   if(comment == "") comment = "NeuroTrade";

   if(cmdId == "" || WasCmdProcessed(cmdId)) return;
   MarkCmdProcessed(cmdId);

   if(action == "PING") {
      SendAck(cmdId, "OK", 0, 0.0, "Pong");
      return;
   }

   bool isReal = AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_REAL;
   if(isReal && !InpAllowLiveTrading) {
      SendAck(cmdId, "BLOCKED", 0, 0.0, "Live trading blocked: set InpAllowLiveTrading=true after Demo verification");
      return;
   }

   if(action == "BUY" || action == "SELL") {
      if(PositionsTotal() >= InpMaxOpenPositions) {
         SendAck(cmdId, "REJECTED", 0, 0.0, "Max open positions limit reached");
         return;
      }
      string reqSym = sym;
      sym = ResolveBrokerSymbol(sym, true);
      if(sym != reqSym) {
         PrintFormat("[NeuroTradeBridge] Auto-resolved symbol '%s' -> '%s'", reqSym, sym);
      }
      SymbolSelect(sym, true);
      bool isBuy = (action == "BUY");
      double normVol = NormalizeLots(sym, vol);
      double normSl = NormalizePriceToTick(sym, sl);
      double normTp = NormalizePriceToTick(sym, tp);
      string stopErr = ValidateStopsLevel(sym, isBuy, normSl, normTp, true);
      if(stopErr != "") {
         PrintFormat("[NeuroTradeBridge] Pre-check rejected %s %s: %s", action, sym, stopErr);
         SendAck(cmdId, "REJECTED", 0, 0.0, stopErr);
         return;
      }
      trade.SetExpertMagicNumber(InpMagic);
      trade.SetDeviationInPoints(InpDeviationPts);
      trade.SetTypeFillingBySymbol(sym);
      bool ok = isBuy
         ? trade.Buy(normVol, sym, 0.0, normSl, normTp, comment)
         : trade.Sell(normVol, sym, 0.0, normSl, normTp, comment);
      ulong dealTicket = trade.ResultOrder();
      double fillPx = trade.ResultPrice();
      string resMsg = ok
         ? trade.ResultRetcodeDescription()
         : StringFormat("Ret %u: %s", trade.ResultRetcode(), trade.ResultRetcodeDescription());
      if(!ok) PrintFormat("[NeuroTradeBridge] %s %s rejected -> %s", action, sym, resMsg);
      SendAck(cmdId, ok ? "FILLED" : "REJECTED", dealTicket, fillPx, resMsg);
      return;
   }

   if(action == "CLOSE" && ticket > 0) {
      if(PositionSelectByTicket(ticket)) {
         trade.SetTypeFillingBySymbol(PositionGetString(POSITION_SYMBOL));
      }
      bool ok = trade.PositionClose(ticket, InpDeviationPts);
      if(ok) g_lastClosedScan = 0;
      string resMsg = ok ? trade.ResultRetcodeDescription() : StringFormat("Ret %u: %s", trade.ResultRetcode(), trade.ResultRetcodeDescription());
      SendAck(cmdId, ok ? "CLOSED" : "REJECTED", ticket, trade.ResultPrice(), resMsg);
      return;
   }

   if(action == "PARTIAL_CLOSE" && ticket > 0) {
      if(!PositionSelectByTicket(ticket)) {
         SendAck(cmdId, "REJECTED", ticket, 0.0, "Position ticket not found");
         return;
      }
      string posSym = PositionGetString(POSITION_SYMBOL);
      trade.SetTypeFillingBySymbol(posSym);
      double normVol = NormalizeLots(posSym, vol);
      bool ok = trade.PositionClosePartial(ticket, normVol, InpDeviationPts);
      if(ok) g_lastClosedScan = 0;
      string resMsg = ok ? trade.ResultRetcodeDescription() : StringFormat("Ret %u: %s", trade.ResultRetcode(), trade.ResultRetcodeDescription());
      SendAck(cmdId, ok ? "PARTIAL_CLOSED" : "REJECTED", ticket, trade.ResultPrice(), resMsg);
      return;
   }

   if(action == "MODIFY_SLTP" && ticket > 0) {
      if(!PositionSelectByTicket(ticket)) {
         SendAck(cmdId, "REJECTED", ticket, 0.0, "Position ticket not found");
         return;
      }
      string posSym = PositionGetString(POSITION_SYMBOL);
      bool isPosBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double normSl = NormalizePriceToTick(posSym, sl);
      double normTp = NormalizePriceToTick(posSym, tp);
      string stopErr = ValidateStopsLevel(posSym, isPosBuy, normSl, normTp);
      if(stopErr != "") {
         SendAck(cmdId, "REJECTED", ticket, 0.0, stopErr);
         return;
      }
      bool ok = trade.PositionModify(ticket, normSl, normTp);
      string resMsg = ok ? trade.ResultRetcodeDescription() : StringFormat("Ret %u: %s", trade.ResultRetcode(), trade.ResultRetcodeDescription());
      SendAck(cmdId, ok ? "MODIFIED" : "REJECTED", ticket, 0.0, resMsg);
      return;
   }

   if(action == "CLOSE_ALL") {
      int closed = 0;
      for(int i = PositionsTotal() - 1; i >= 0; i--) {
         ulong tk = PositionGetTicket(i);
         if(tk > 0 && PositionSelectByTicket(tk)) {
            trade.SetTypeFillingBySymbol(PositionGetString(POSITION_SYMBOL));
            if(trade.PositionClose(tk, InpDeviationPts)) closed++;
         }
      }
      if(closed > 0) g_lastClosedScan = 0;
      SendAck(cmdId, "CLOSED_ALL", 0, 0.0, StringFormat("Closed %d position(s)", closed));
      return;
   }

   SendAck(cmdId, "IGNORED", ticket, 0.0, "Unhandled command: " + action);
}

void ProcessPollResponse(const string respText) {
   int arrStart = StringFind(respText, "\"commands\":[");
   if(arrStart < 0) return;
   int i = arrStart + StringLen("\"commands\":[");
   int len = StringLen(respText);
   while(i < len) {
      int objStart = StringFind(respText, "{", i);
      if(objStart < 0) break;
      int objEnd = StringFind(respText, "}", objStart);
      if(objEnd < 0) break;
      string obj = StringSubstr(respText, objStart, objEnd - objStart + 1);
      ExecuteCommandObj(obj);
      i = objEnd + 1;
      string nextCh = StringSubstr(respText, i, 1);
      if(nextCh == "]") break;
   }
}

datetime g_lastClosedScan   = 0;
int      g_lastClosedPosCnt = -1;
string   g_cachedClosedJson = "[]";

string DealReasonToStr(long reason) {
   if (reason == DEAL_REASON_SL)     return "MT5_SL";
   if (reason == DEAL_REASON_TP)     return "MT5_TP";
   if (reason == DEAL_REASON_EXPERT) return "MT5_EA";
   if (reason == DEAL_REASON_SO)     return "MT5_SO";
   return "MT5_CLOSED";
}

string BuildClosedDealsJson() {
   datetime nowSrv = TimeCurrent();
   datetime nowGmt = TimeGMT();
   int curPosCnt = PositionsTotal();
   if (g_lastClosedScan > 0 && curPosCnt == g_lastClosedPosCnt && (nowGmt - g_lastClosedScan) < 10) {
      return g_cachedClosedJson;
   }

   datetime endT = nowSrv + 86400;
   if (endT < nowGmt + 86400) endT = nowGmt + 86400;
   datetime startT = endT - 90 * 86400;
   if (!HistorySelect(startT, endT)) {
      return g_cachedClosedJson;
   }

   long srvRef = (long)TimeTradeServer();
   if (srvRef <= 0) srvRef = (long)nowSrv;
   long srvDiff = srvRef - (long)nowGmt;
   long brokerOffsetSec = (srvDiff >= -50400 && srvDiff <= 50400)
      ? ((long)MathRound((double)srvDiff / 900.0) * 900)
      : 0;

   int total = HistoryDealsTotal();
   string out = "[";
   int exported = 0;

   for (int i = total - 1; i >= 0 && exported < 25; i--) {
      ulong dTicket = HistoryDealGetTicket(i);
      if (dTicket == 0) continue;

      long dType = HistoryDealGetInteger(dTicket, DEAL_TYPE);
      if (dType != DEAL_TYPE_BUY && dType != DEAL_TYPE_SELL) continue;

      long dEntry = HistoryDealGetInteger(dTicket, DEAL_ENTRY);
      if (dEntry != DEAL_ENTRY_OUT && dEntry != DEAL_ENTRY_OUT_BY && dEntry != DEAL_ENTRY_INOUT) continue;

      ulong posId = (ulong)HistoryDealGetInteger(dTicket, DEAL_POSITION_ID);
      string dSym = HistoryDealGetString(dTicket, DEAL_SYMBOL);
      double dVol = HistoryDealGetDouble(dTicket, DEAL_VOLUME);
      double dExit = HistoryDealGetDouble(dTicket, DEAL_PRICE);
      double dProfit = HistoryDealGetDouble(dTicket, DEAL_PROFIT);
      double dSwap = HistoryDealGetDouble(dTicket, DEAL_SWAP);
      double dComm = HistoryDealGetDouble(dTicket, DEAL_COMMISSION);
      double dNet = dProfit + dSwap + dComm;
      long dReason = HistoryDealGetInteger(dTicket, DEAL_REASON);
      string dComment = HistoryDealGetString(dTicket, DEAL_COMMENT);
      datetime dTime = (datetime)HistoryDealGetInteger(dTicket, DEAL_TIME);
      long dUtcSec = (long)dTime - brokerOffsetSec;
      string dBrokerStr = TimeToString(dTime, TIME_DATE | TIME_MINUTES);
      StringReplace(dBrokerStr, ".", "-");

      double dInPrice = 0.0;
      for (int j = i - 1; j >= 0; j--) {
         ulong inTicket = HistoryDealGetTicket(j);
         if (inTicket == 0) continue;
         if ((ulong)HistoryDealGetInteger(inTicket, DEAL_POSITION_ID) != posId) continue;
         long inEntry = HistoryDealGetInteger(inTicket, DEAL_ENTRY);
         if (inEntry == DEAL_ENTRY_IN || inEntry == DEAL_ENTRY_INOUT) {
            dInPrice = HistoryDealGetDouble(inTicket, DEAL_PRICE);
            break;
         }
      }

      int digs = (int)SymbolInfoInteger(dSym, SYMBOL_DIGITS);
      if (digs <= 0 || digs > 8) digs = 2;
      string posSide = (dType == DEAL_TYPE_SELL) ? "LONG" : "SHORT";
      string item = StringFormat(
         "{\"dealTicket\":%I64u,\"positionId\":%I64u,\"symbol\":\"%s\",\"side\":\"%s\",\"lots\":%.2f,\"entryPrice\":%s,\"exitPrice\":%s,\"profit\":%.2f,\"swap\":%.2f,\"commission\":%.2f,\"netProfit\":%.2f,\"closeTime\":%I64d,\"brokerTime\":\"%s\",\"reason\":\"%s\",\"comment\":\"%s\"}",
         dTicket, posId, JsonEscape(dSym), posSide, dVol,
         DoubleToString(dInPrice, digs), DoubleToString(dExit, digs),
         dProfit, dSwap, dComm, dNet, dUtcSec, JsonEscape(dBrokerStr),
         DealReasonToStr(dReason), JsonEscape(dComment)
      );
      if (exported > 0) out += ",";
      out += item;
      exported++;
   }

   out += "]";
   g_cachedClosedJson = out;
   g_lastClosedScan = nowGmt;
   g_lastClosedPosCnt = curPosCnt;
   return g_cachedClosedJson;
}

string BuildStateJson() {
   long login = AccountInfoInteger(ACCOUNT_LOGIN);
   string srv = AccountInfoString(ACCOUNT_SERVER);
   string comp = AccountInfoString(ACCOUNT_COMPANY);
   string curr = AccountInfoString(ACCOUNT_CURRENCY);
   bool isDemo = AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_REAL;
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   double eq  = AccountInfoDouble(ACCOUNT_EQUITY);
   double fm  = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   double mgn = AccountInfoDouble(ACCOUNT_MARGIN);
   double pfl = AccountInfoDouble(ACCOUNT_PROFIT);

   string posJson = "[";
   int pTot = PositionsTotal();
   bool firstPos = true;
   for(int i = 0; i < pTot; i++) {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(!firstPos) posJson += ",";
      firstPos = false;
      string pSym = PositionGetString(POSITION_SYMBOL);
      long pType = PositionGetInteger(POSITION_TYPE);
      string side = (pType == POSITION_TYPE_BUY) ? "LONG" : "SHORT";
      double lots = PositionGetDouble(POSITION_VOLUME);
      double opPx = PositionGetDouble(POSITION_PRICE_OPEN);
      double curPx = PositionGetDouble(POSITION_PRICE_CURRENT);
      double pSl = PositionGetDouble(POSITION_SL);
      double pTp = PositionGetDouble(POSITION_TP);
      double pPf = PositionGetDouble(POSITION_PROFIT);
      long pTime = PositionGetInteger(POSITION_TIME);
      posJson += StringFormat(
         "{\"ticket\":%I64u,\"symbol\":\"%s\",\"side\":\"%s\",\"lots\":%.2f,\"entryPrice\":%.5f,\"currentPrice\":%.5f,\"sl\":%.5f,\"tp\":%.5f,\"profit\":%.2f,\"time\":%I64d}",
         tk, JsonEscape(pSym), side, lots, opPx, curPx, pSl, pTp, pPf, pTime
      );
   }
   posJson += "]";

   string resolvedGold = ResolveBrokerSymbol(InpGoldSym, false);
   string resolvedBtc = ResolveBrokerSymbol(InpBtcSym, false);
   string quotesJson = "{";
   string syms[2];
   syms[0] = resolvedGold;
   syms[1] = resolvedBtc;
   bool firstQ = true;
   for(int j = 0; j < 2; j++) {
      string qs = syms[j];
      if(qs == "") continue;
      double bid = 0.0, ask = 0.0;
      if(HasLiveTick(qs, bid, ask)) {
         int dig = (int)SymbolInfoInteger(qs, SYMBOL_DIGITS);
         if(!firstQ) quotesJson += ",";
         firstQ = false;
         quotesJson += StringFormat("\"%s\":{\"bid\":%.*f,\"ask\":%.*f,\"digits\":%d}",
            JsonEscape(qs), dig, bid, dig, ask, dig);
      }
   }
   quotesJson += "}";

   string closedJson = BuildClosedDealsJson();

   return StringFormat(
      "{\"login\":\"%I64d\",\"server\":\"%s\",\"company\":\"%s\",\"currency\":\"%s\",\"isDemo\":%s,\"balance\":%.2f,\"equity\":%.2f,\"freeMargin\":%.2f,\"margin\":%.2f,\"profit\":%.2f,\"goldSym\":\"%s\",\"btcSym\":\"%s\",\"positions\":%s,\"closedDeals\":%s,\"quotes\":%s}",
      login, JsonEscape(srv), JsonEscape(comp), JsonEscape(curr), (isDemo ? "true" : "false"),
      bal, eq, fm, mgn, pfl, JsonEscape(resolvedGold), JsonEscape(resolvedBtc), posJson, closedJson, quotesJson
   );
}

int OnInit() {
   if(StringLen(InpBridgeSecret) < 12) {
      Print("[NeuroTradeBridge] ERROR: Set InpBridgeSecret (at least 12 chars matching /etc/neurotrade-bridge.env).");
      return(INIT_PARAMETERS_INCORRECT);
   }
   SymbolSelect(InpGoldSym, true);
   SymbolSelect(InpBtcSym, true);
   EventSetMillisecondTimer(MathMax(500, InpPollMs));
   Print("[NeuroTradeBridge] Started polling ", InpRelayUrl, "/ea/poll every ", MathMax(500, InpPollMs), "ms");
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason) {
   EventKillTimer();
}

void OnTimer() {
   string payload = BuildStateJson();
   uchar data[];
   uchar result[];
   string respHeaders;
   StringToCharArray(payload, data, 0, WHOLE_ARRAY, CP_UTF8);
   ArrayResize(data, ArraySize(data) - 1);
   string hdrs = "Content-Type: application/json\r\nX-Bridge-Secret: " + InpBridgeSecret + "\r\n";

   ResetLastError();
   int status = WebRequest("POST", InpRelayUrl + "/ea/poll", hdrs, 3000, data, result, respHeaders);
   if(status == -1) {
      int err = GetLastError();
      PrintFormat("[NeuroTradeBridge] WebRequest error %d (Tools -> Options -> Expert Advisors -> Allow WebRequest for %s)", err, InpRelayUrl);
      return;
   }
   if(status == 200) {
      g_lastPollHttpErr = 0;
      string respText = CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8);
      ProcessPollResponse(respText);
   } else {
      uint nowTick = GetTickCount();
      if(status != g_lastPollHttpErr || (nowTick - g_lastPollErrLogMs) >= 10000) {
         g_lastPollHttpErr = status;
         g_lastPollErrLogMs = nowTick;
         string errBody = StringSubstr(CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8), 0, 120);
         PrintFormat("[NeuroTradeBridge] Poll HTTP %d (check InpBridgeSecret / relay): %s", status, errBody);
      }
   }
}
